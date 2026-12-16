import Darwin
import Foundation

/// A peer seen on the local network. `name` is the peer's short subdomain
/// without the `.stolnk.com` suffix; it is optional because older builds only
/// announce their device id. Legacy peers are still tracked, but the send UI
/// only offers peers that told us their name.
struct LanPeer: Identifiable, Hashable {
	let deviceID: String
	let name: String?

	var id: String { deviceID }
}

/// LocalSend-style presence discovery: a small JSON announcement sent to a
/// multicast group, no mDNS/Bonjour. The device id is the identity; the
/// optional name (short subdomain) makes it a send target, and the account
/// device list decides whether it is shown in "My Devices".
@MainActor
final class LanPresence {
	private static let group = "224.0.0.167"
	private static let port: UInt16 = 53318
	private static let announceInterval: TimeInterval = 3
	private static let peerTTL: TimeInterval = 15

	var onChange: (([LanPeer]) -> Void)?

	private struct PeerRecord {
		var name: String?
		var lastSeen: Date
	}

	private var socketFD: Int32 = -1
	private var readSource: DispatchSourceRead?
	private var timer: DispatchSourceTimer?
	private var deviceID = ""
	private var deviceName = ""
	private var peers: [String: PeerRecord] = [:]
	private var lastPeers: [LanPeer] = []

	private static func preferredIPv4() -> in_addr? {
		var addrs: UnsafeMutablePointer<ifaddrs>?
		guard getifaddrs(&addrs) == 0 else { return nil }
		defer { freeifaddrs(addrs) }
		var wifi: in_addr?
		var fallback: in_addr?
		var pointer = addrs
		while let current = pointer {
			let interface = current.pointee
			pointer = interface.ifa_next
			guard let address = interface.ifa_addr,
			      address.pointee.sa_family == UInt8(AF_INET) else { continue }
			let name = String(cString: interface.ifa_name)
			if name.hasPrefix("lo") || name.hasPrefix("pdp_ip") ||
				name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") {
				continue
			}
			let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
				$0.pointee.sin_addr
			}
			if name == "en0" {
				wifi = ip
			} else if fallback == nil {
				fallback = ip
			}
		}
		return wifi ?? fallback
	}

	func start(deviceID: String, name: String?) {
		NSLog("StolnkLAN start device=%@ name=%@", deviceID, name ?? "-")
		stop()
		guard !deviceID.isEmpty else { return }
		self.deviceID = deviceID
		self.deviceName = Self.normalisedName(name) ?? ""

		let fd = socket(AF_INET, SOCK_DGRAM, 0)
		guard fd >= 0 else { return }
		var reuse: Int32 = 1
		setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
		setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
		var broadcast: Int32 = 1
		setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))
		var loop: UInt8 = 1
		setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))
		var ttl: UInt8 = 1
		setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

		var address = sockaddr_in()
		address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		address.sin_family = sa_family_t(AF_INET)
		address.sin_port = Self.port.bigEndian
		address.sin_addr.s_addr = INADDR_ANY
		let bound = withUnsafePointer(to: &address) { pointer in
			pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
				bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
			}
		}
		guard bound == 0 else {
			close(fd)
			return
		}

		// iOS may route multicast through cellular (pdp_ip0) even when Wi-Fi is
		// connected, so pin the outgoing interface and membership to Wi-Fi.
		let preferred = Self.preferredIPv4()
		if var preferred {
			setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &preferred,
			           socklen_t(MemoryLayout<in_addr>.size))
		}
		NSLog("StolnkLAN iface=%@", preferred.map { String(cString: inet_ntoa($0)) } ?? "-")

		var membership = ip_mreq()
		membership.imr_multiaddr.s_addr = inet_addr(Self.group)
		membership.imr_interface = preferred ?? in_addr(s_addr: INADDR_ANY)
		guard setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership,
		                  socklen_t(MemoryLayout<ip_mreq>.size)) == 0 else {
			close(fd)
			return
		}

		let flags = fcntl(fd, F_GETFL, 0)
		_ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
		socketFD = fd

		let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
		source.setEventHandler { [weak self] in
			self?.receiveAvailable()
		}
		source.setCancelHandler {
			close(fd)
		}
		source.resume()
		readSource = source

		let timer = DispatchSource.makeTimerSource(queue: .main)
		timer.schedule(deadline: .now(), repeating: Self.announceInterval)
		timer.setEventHandler { [weak self] in
			self?.tick()
		}
		timer.resume()
		self.timer = timer
		tick()
	}

	func stop() {
		timer?.cancel()
		timer = nil
		let fd = socketFD
		if fd >= 0 {
			send(type: "bye")
			socketFD = -1
			if let source = readSource {
				readSource = nil
				source.cancel()
			} else {
				close(fd)
			}
		} else if let source = readSource {
			readSource = nil
			source.cancel()
		}
		deviceID = ""
		deviceName = ""
		peers.removeAll()
		if !lastPeers.isEmpty {
			lastPeers = []
			onChange?([])
		}
	}

	private func tick() {
		send(type: "announce")
		prunePeers()
	}

	private func sendBroadcast(type: String) {
		var address = sockaddr_in()
		address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		address.sin_family = sa_family_t(AF_INET)
		address.sin_port = Self.port.bigEndian
		address.sin_addr.s_addr = inet_addr("255.255.255.255")
		send(type: type, to: address)
	}

	private func send(type: String, to unicast: sockaddr_in? = nil) {
		NSLog("StolnkLAN send type=%@ device=%@ name=%@ unicast=%@", type, deviceID, deviceName, unicast == nil ? "no" : "yes")
		guard socketFD >= 0, !deviceID.isEmpty else { return }
		var payload: [String: Any] = [
			"app": "stolnk",
			"v": 1,
			"type": type,
			"device": deviceID,
		]
		// `name` is optional in the protocol; only advertise it when known.
		if !deviceName.isEmpty { payload["name"] = deviceName }
		guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }

		var address = unicast ?? sockaddr_in()
		address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		address.sin_family = sa_family_t(AF_INET)
		address.sin_port = Self.port.bigEndian
		if unicast == nil {
			address.sin_addr.s_addr = inet_addr(Self.group)
		}
		let sent = data.withUnsafeBytes { buffer in
			withUnsafePointer(to: &address) { pointer in
				pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
					sendto(socketFD, buffer.baseAddress, buffer.count, 0, sockaddrPointer,
					       socklen_t(MemoryLayout<sockaddr_in>.size))
				}
			}
		}
		NSLog("StolnkLAN sendto target=%@ result=%d errno=%d", String(cString: inet_ntoa(address.sin_addr)), sent, errno)
	}

	private func receiveAvailable() {
		guard socketFD >= 0 else { return }
		var buffer = [UInt8](repeating: 0, count: 1024)
		while true {
			var from = sockaddr_storage()
			var fromLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
			let count = withUnsafeMutablePointer(to: &from) { pointer in
				pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
					recvfrom(socketFD, &buffer, buffer.count, 0, $0, &fromLength)
				}
			}
			if count <= 0 { break }
			var sender: sockaddr_in?
			if from.ss_family == sa_family_t(AF_INET) {
				sender = withUnsafePointer(to: &from) {
					$0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
				}
			}
			handle(Data(buffer.prefix(count)), from: sender)
		}
	}

	private func handle(_ data: Data, from sender: sockaddr_in?) {
		guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      object["app"] as? String == "stolnk",
		      (object["v"] as? Int) == 1,
		      let type = object["type"] as? String,
		      let device = object["device"] as? String,
		      !device.isEmpty,
		      device != deviceID else { return }

		// Missing `name` is valid (legacy peers): keep tracking the device so
		// the account badge still works, but leave its display name nil.
		let name = Self.normalisedName(object["name"] as? String)

		switch type {
		case "announce":
			peers[device] = PeerRecord(name: name, lastSeen: Date())
			// Some Wi-Fi APs drop client-to-client multicast (sendto returns
			// EHOSTUNREACH). Reply unicast to every announce, not only the first:
			// the peer may have restarted and needs our announcement again.
			if let sender {
				send(type: "announce", to: sender)
			}
			// Some APs block both multicast and direct client-to-client unicast.
			sendBroadcast(type: "announce")
			notifyIfChanged()
		case "bye":
			if peers.removeValue(forKey: device) != nil { notifyIfChanged() }
		default:
			break
		}
	}

	private func prunePeers() {
		let cutoff = Date().addingTimeInterval(-Self.peerTTL)
		let stale = peers.filter { $0.value.lastSeen < cutoff }.map(\.key)
		guard !stale.isEmpty else { return }
		for key in stale { peers.removeValue(forKey: key) }
		notifyIfChanged()
	}

	private func notifyIfChanged() {
		let current = peers
			.map { LanPeer(deviceID: $0.key, name: $0.value.name) }
			.sorted { lhs, rhs in
				let left = (lhs.name ?? "").lowercased()
				let right = (rhs.name ?? "").lowercased()
				if left != right { return left < right }
				return lhs.deviceID < rhs.deviceID
			}
		guard current != lastPeers else { return }
		lastPeers = current
		onChange?(current)
	}

	private static func normalisedName(_ raw: String?) -> String? {
		guard let raw else { return nil }
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		return trimmed.isEmpty ? nil : trimmed
	}
}
