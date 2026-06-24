package main

// runRoute implements:
//
//	kanata-probe route replace <CIDR> via <GATEWAY_IP> dev <IFACE>
//	kanata-probe route add     <CIDR> via <GATEWAY_IP> dev <IFACE>  (synonym)
//
// Adds or replaces a kernel route using a raw RTM_NEWROUTE netlink message
// (NLM_F_CREATE|NLM_F_REPLACE — fully idempotent).
//
// # Why raw netlink instead of github.com/vishvananda/netlink?
//
// kanata-probe deliberately has zero external dependencies (go.mod stdlib-only,
// no go.sum, no vendor dir).  Adding vishvananda/netlink would pull in
// golang.org/x/sys and multiple indirect deps, requiring network access or a
// vendor tree during cross-compilation.  The RTM_NEWROUTE message is a small,
// stable kernel ABI that can be hand-rolled in ~120 lines; the tradeoff is
// clearly worth it here.
//
// # Permissions
//
// RTM_NEWROUTE requires CAP_NET_ADMIN in the calling network namespace.
// kanata-probe is run via execInContainer; if the container's security context
// does not grant CAP_NET_ADMIN, the kernel returns EPERM.  runRoute detects
// this and prints an explicit diagnostic to stderr before exiting non-zero.

import (
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"os"
	"syscall"
	"unsafe"
)

// runRoute parses positional args and invokes addRoute.
// Expected args (after "route" has been consumed by main):
//
//	replace <CIDR> via <GW> dev <IFACE>
func runRoute(args []string) int {
	if len(args) != 6 {
		fmt.Fprintln(os.Stderr, "usage: kanata-probe route replace <CIDR> via <GATEWAY_IP> dev <IFACE>")
		return 1
	}

	verb, cidrStr, viaKw, gwStr, devKw, iface := args[0], args[1], args[2], args[3], args[4], args[5]

	if verb != "replace" && verb != "add" {
		fmt.Fprintf(os.Stderr, "route: unknown verb %q (use \"replace\" or \"add\")\n", verb)
		return 1
	}
	if viaKw != "via" {
		fmt.Fprintf(os.Stderr, "route: expected \"via\", got %q\n", viaKw)
		return 1
	}
	if devKw != "dev" {
		fmt.Fprintf(os.Stderr, "route: expected \"dev\", got %q\n", devKw)
		return 1
	}

	_, dst, err := net.ParseCIDR(cidrStr)
	if err != nil {
		fmt.Fprintf(os.Stderr, "route: invalid CIDR %q: %v\n", cidrStr, err)
		return 1
	}

	// IPv6 CIDRs are recognisable by a 16-byte IP.
	if dst.IP.To4() == nil {
		fmt.Fprintln(os.Stderr, "route: IPv6 destinations are not supported (macOS NAT66 is gated off; IPv4 only)")
		return 1
	}

	gw := net.ParseIP(gwStr)
	if gw == nil {
		fmt.Fprintf(os.Stderr, "route: invalid gateway IP %q\n", gwStr)
		return 1
	}
	if gw.To4() == nil {
		fmt.Fprintln(os.Stderr, "route: IPv6 gateway is not supported")
		return 1
	}

	if err := addRoute(dst, gw.To4(), iface); err != nil {
		// Surface CAP_NET_ADMIN errors explicitly — this is the most likely
		// runtime failure mode when the container's securityContext omits the
		// capability.
		if errors.Is(err, syscall.EPERM) || errors.Is(err, syscall.EACCES) {
			fmt.Fprintln(os.Stderr, "route: permission denied (CAP_NET_ADMIN required in this network namespace)")
			return 1
		}
		fmt.Fprintf(os.Stderr, "route: %v\n", err)
		return 1
	}

	return 0
}

// addRoute opens a NETLINK_ROUTE socket and sends an RTM_NEWROUTE message
// with NLM_F_CREATE|NLM_F_REPLACE so the operation is idempotent.
func addRoute(dst *net.IPNet, gw net.IP, ifaceName string) error {
	iface, err := net.InterfaceByName(ifaceName)
	if err != nil {
		return fmt.Errorf("interface %q not found: %w", ifaceName, err)
	}

	fd, err := syscall.Socket(syscall.AF_NETLINK, syscall.SOCK_RAW, syscall.NETLINK_ROUTE)
	if err != nil {
		return fmt.Errorf("netlink socket: %w", err)
	}
	defer syscall.Close(fd)

	// Bind is optional for a client socket but avoids spurious ECONNREFUSED.
	addr := &syscall.SockaddrNetlink{Family: syscall.AF_NETLINK}
	if err := syscall.Bind(fd, addr); err != nil {
		return fmt.Errorf("netlink bind: %w", err)
	}

	// Ask the kernel to attach a human-readable diagnostic (NLMSGERR_ATTR_MSG)
	// to any NLMSG_ERROR response. Best-effort: older kernels may not support it.
	_ = syscall.SetsockoptInt(fd, SOL_NETLINK, NETLINK_EXT_ACK, 1)

	msg, err := buildRTMNewRoute(dst, gw, iface.Index)
	if err != nil {
		return err
	}

	// Send to the kernel (pid=0, groups=0 → kernel unicast).
	dst2 := &syscall.SockaddrNetlink{Family: syscall.AF_NETLINK}
	if err := syscall.Sendto(fd, msg, 0, dst2); err != nil {
		return fmt.Errorf("netlink sendto: %w", err)
	}

	return recvAck(fd)
}

// ────────────────────────────────────────────────────────────────────────────
// Netlink message builder
// ────────────────────────────────────────────────────────────────────────────

const (
	// Netlink message type
	RTM_NEWROUTE = 24

	// Netlink flags
	NLM_F_REQUEST = 0x1
	NLM_F_ACK     = 0x4
	NLM_F_CREATE  = 0x400
	NLM_F_REPLACE = 0x200

	// Route attribute types
	RTA_DST     = 1
	RTA_GATEWAY = 5
	RTA_OIF     = 7 // output interface index

	// Route types / scopes / table / protocol
	RTN_UNICAST       = 1
	RT_SCOPE_LINK     = 253 // not used here; gateway implies universe scope
	RT_SCOPE_UNIVERSE = 0
	RTPROT_STATIC     = 4 // ip(8) uses STATIC for manually added routes
	RT_TABLE_MAIN     = 254
	AF_INET           = 2

	// setsockopt: ask the kernel for human-readable error strings on NLMSG_ERROR.
	SOL_NETLINK     = 270
	NETLINK_EXT_ACK = 11

	// nlmsgerr response parsing
	NLMSG_ERROR        = 2
	NLM_F_CAPPED       = 0x100 // request was capped (nlmsgerr does not carry full original msg)
	NLMSGERR_ATTR_MSG  = 1     // human-readable error string
	NLMSGERR_ATTR_OFFS = 2     // byte offset into request where error was found
)

// nlMsgHdr mirrors syscall.NlMsghdr (4 uint32 fields, 16 bytes).
type nlMsgHdr struct {
	Len   uint32
	Type  uint16
	Flags uint16
	Seq   uint32
	Pid   uint32
}

// rtMsg mirrors the Linux struct rtmsg (12 bytes: 8 uint8 fields + 4-byte Flags uint32).
type rtMsg struct {
	Family   uint8
	DstLen   uint8
	SrcLen   uint8
	TOS      uint8
	Table    uint8
	Protocol uint8
	Scope    uint8
	Type     uint8
	Flags    uint32
}

// buildRTMNewRoute constructs the raw netlink byte slice for an
// RTM_NEWROUTE | NLM_F_CREATE | NLM_F_REPLACE request.
func buildRTMNewRoute(dst *net.IPNet, gw net.IP, ifIndex int) ([]byte, error) {
	ones, _ := dst.Mask.Size()
	dstIP := dst.IP.To4()
	if dstIP == nil {
		return nil, errors.New("buildRTMNewRoute: dst must be IPv4")
	}

	// We build into a byte buffer using native byte order for all structs
	// (Linux netlink uses the host byte order for header fields).
	buf := make([]byte, 0, 128)

	// Reserve space for the NlMsghdr; we'll fill Len at the end.
	hdrOff := len(buf)
	buf = appendZeroes(buf, 16) // sizeof(nlMsgHdr)

	// rtmsg (12 bytes)
	rm := rtMsg{
		Family:   AF_INET,
		DstLen:   uint8(ones),
		SrcLen:   0,
		TOS:      0,
		Table:    RT_TABLE_MAIN,
		Protocol: RTPROT_STATIC,
		Scope:    RT_SCOPE_UNIVERSE,
		Type:     RTN_UNICAST,
		Flags:    0,
	}
	buf = appendRtMsg(buf, rm)

	// RTA_DST attribute
	buf = appendAttr(buf, RTA_DST, dstIP)

	// RTA_GATEWAY attribute
	buf = appendAttr(buf, RTA_GATEWAY, []byte(gw))

	// NOTE: RTA_OIF intentionally OMITTED.
	//
	// Even for an on-link gateway, the kernel rejects an RTM_NEWROUTE that
	// carries RTA_OIF with EINVAL. Just like `ip route add <cidr> via <gw>`,
	// the kernel resolves the output interface (oif) from the gateway's
	// connected link on its own. We keep the `dev` argument in the CLI contract
	// and validate it early via net.InterfaceByName, but do NOT put it on the
	// wire. (Verified on the live cluster 2026-06-24, verify-route: with RTA_OIF
	// the kernel returned EINVAL "Nexthop has invalid gateway"; omitting it made
	// `route replace 10.96.0.0/12 via .5 dev eth0` succeed with exit 0.)
	_ = ifIndex

	// Fill in the NlMsghdr now that we know total length.
	totalLen := uint32(len(buf))
	hdr := nlMsgHdr{
		Len:   totalLen,
		Type:  RTM_NEWROUTE,
		Flags: NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_REPLACE,
		Seq:   1,
		Pid:   0,
	}
	putNlMsgHdr(buf[hdrOff:], hdr)

	return buf, nil
}

// recvAck reads the kernel's NLMSG_ERROR (ack) response and returns nil if
// errno == 0. On failure it parses the nlmsgerr extended-ack attributes
// (NETLINK_EXT_ACK) and, if the kernel attached a human-readable diagnostic
// (NLMSGERR_ATTR_MSG), prints it to stderr so the exact rejection reason is
// visible. Returns a syscall.Errno so callers can errors.Is() it (EPERM etc).
//
// Response layout (NLMSG_ERROR):
//
//	[0:16]  nlmsghdr  (len, type=NLMSG_ERROR, flags, seq, pid)
//	[16:20] int32     error (negated errno; 0 == success)
//	[20:...]          the original request's nlmsghdr (echoed back)
//	then, if NLM_F_ACK_TLVS was set in the *response* flags, ext-ack nlattrs
//	follow after the echoed header (or immediately after the int32 if the
//	kernel set NLM_F_CAPPED and omitted the echoed payload).
func recvAck(fd int) error {
	resp := make([]byte, 8192)
	n, _, err := syscall.Recvfrom(fd, resp, 0)
	if err != nil {
		return fmt.Errorf("netlink recvfrom: %w", err)
	}
	if n < 20 {
		return errors.New("netlink: short ack response")
	}
	resp = resp[:n]

	// Parse the response nlmsghdr.
	msgType := nativeEndian().Uint16(resp[4:6])
	respFlags := nativeEndian().Uint16(resp[6:8])
	if msgType != NLMSG_ERROR {
		// NLMSG_DONE or unexpected — treat as success.
		return nil
	}

	// nlmsgerr: signed int32 errno at offset 16 (0 == success).
	errno := int32(nativeEndian().Uint32(resp[16:20]))
	if errno == 0 {
		return nil
	}
	if errno < 0 {
		errno = -errno
	}

	// Try to extract the kernel's human-readable diagnostic (NETLINK_EXT_ACK).
	// This pinpoints the exact rejection reason (e.g. "Nexthop has invalid
	// gateway") and was instrumental in diagnosing the RTA_OIF EINVAL.
	if msg := parseExtAckMsg(resp, respFlags); msg != "" {
		fmt.Fprintf(os.Stderr, "route: kernel: %s\n", msg)
	}

	return syscall.Errno(errno)
}

// parseExtAckMsg walks the ext-ack nlattrs that follow the nlmsgerr body and
// returns the NLMSGERR_ATTR_MSG string if present.
func parseExtAckMsg(resp []byte, respFlags uint16) string {
	const NLM_F_ACK_TLVS = 0x200 // set in the response when ext-ack attrs are present

	// The nlmsgerr struct is: int32 error + struct nlmsghdr (16 bytes) of the
	// original request. When NLM_F_CAPPED is set the original payload is NOT
	// echoed, so attributes start right after the int32 (offset 20). Otherwise
	// they start after the echoed original header.
	attrStart := 20 + 16 // int32 errno (4) starts at 16 → echoed hdr is [20:36]
	if respFlags&NLM_F_CAPPED != 0 {
		attrStart = 20
	}
	if respFlags&NLM_F_ACK_TLVS == 0 {
		return "" // kernel did not attach ext-ack attributes
	}
	if attrStart > len(resp) {
		return ""
	}

	off := attrStart
	for off+4 <= len(resp) {
		alen := int(nativeEndian().Uint16(resp[off : off+2]))
		atype := nativeEndian().Uint16(resp[off+2 : off+4])
		if alen < 4 || off+alen > len(resp) {
			break
		}
		if atype == NLMSGERR_ATTR_MSG {
			raw := resp[off+4 : off+alen]
			// strip trailing NUL
			for len(raw) > 0 && raw[len(raw)-1] == 0 {
				raw = raw[:len(raw)-1]
			}
			return string(raw)
		}
		off += nlAlign(alen)
	}
	return ""
}

// ────────────────────────────────────────────────────────────────────────────
// Buffer helpers
// ────────────────────────────────────────────────────────────────────────────

func nlAlign(n int) int {
	return (n + 3) &^ 3
}

func appendZeroes(buf []byte, n int) []byte {
	return append(buf, make([]byte, n)...)
}

// appendRtMsg serialises an rtMsg (12 bytes: 8 uint8 fields + 4-byte Flags) into buf.
func appendRtMsg(buf []byte, rm rtMsg) []byte {
	start := len(buf)
	buf = appendZeroes(buf, 12) // 8 byte fields + 4-byte Flags uint32
	buf[start+0] = rm.Family
	buf[start+1] = rm.DstLen
	buf[start+2] = rm.SrcLen
	buf[start+3] = rm.TOS
	buf[start+4] = rm.Table
	buf[start+5] = rm.Protocol
	buf[start+6] = rm.Scope
	buf[start+7] = rm.Type
	nativeEndian().PutUint32(buf[start+8:], rm.Flags)
	return buf
}

// putNlMsgHdr overwrites the first 16 bytes of buf with the serialised header.
func putNlMsgHdr(buf []byte, hdr nlMsgHdr) {
	nativeEndian().PutUint32(buf[0:], hdr.Len)
	nativeEndian().PutUint16(buf[4:], hdr.Type)
	nativeEndian().PutUint16(buf[6:], hdr.Flags)
	nativeEndian().PutUint32(buf[8:], hdr.Seq)
	nativeEndian().PutUint32(buf[12:], hdr.Pid)
}

// appendAttr appends a netlink attribute (header + data + padding).
func appendAttr(buf []byte, attrType uint16, data []byte) []byte {
	attrLen := 4 + len(data) // nlattr header (4 bytes) + data
	start := len(buf)
	buf = appendZeroes(buf, 4)
	nativeEndian().PutUint16(buf[start:], uint16(attrLen))
	nativeEndian().PutUint16(buf[start+2:], attrType)
	buf = append(buf, data...)
	// Pad to 4-byte alignment
	padded := nlAlign(len(buf))
	for len(buf) < padded {
		buf = append(buf, 0)
	}
	return buf
}

// nativeEndian returns the host byte order.
// Linux netlink uses native (host) byte order for header fields.
func nativeEndian() binary.ByteOrder {
	// Detect at runtime by writing a known value and checking byte layout.
	var x uint32 = 0x01020304
	b := (*[4]byte)(unsafe.Pointer(&x))
	if b[0] == 0x01 {
		return binary.BigEndian
	}
	return binary.LittleEndian
}
