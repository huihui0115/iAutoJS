//
//  PacketTunnelProvider.swift
//  TunnelProv — iAutoJS 单包内置 10.7.0.1 本机瞬时自回环虚拟网卡扩展
//  仅路由 10.7.0.0/24 本地网段，零外网流量，激活完成后自动断开让位给业务代理 VPN
//

import Darwin
import Foundation
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var tunnelDeviceIp: String = "10.7.0.2"
    private var tunnelFakeIp: String = "10.7.0.1"
    private var tunnelSubnetMask: String = "255.255.255.0"

    private var deviceIpValue: UInt32 = 0
    private var fakeIpValue: UInt32 = 0
    private var isStopping = false

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let protoCfg = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let devIp = (options?["TunnelDeviceIP"] as? String) ?? (protoCfg?["TunnelDeviceIP"] as? String), !devIp.isEmpty {
            tunnelDeviceIp = devIp
        }
        if let fakeIp = (options?["TunnelFakeIP"] as? String) ?? (protoCfg?["TunnelFakeIP"] as? String), !fakeIp.isEmpty {
            tunnelFakeIp = fakeIp
        }
        if let mask = (options?["TunnelSubnetMask"] as? String) ?? (protoCfg?["TunnelSubnetMask"] as? String), !mask.isEmpty {
            tunnelSubnetMask = mask
        }

        deviceIpValue = Self.ipToUInt32(tunnelDeviceIp)
        fakeIpValue = Self.ipToUInt32(tunnelFakeIp)
        isStopping = false

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: tunnelFakeIp)
        let ipv4 = NEIPv4Settings(addresses: [tunnelDeviceIp], subnetMasks: [tunnelSubnetMask])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: tunnelFakeIp, subnetMask: "255.255.255.255")]
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        settings.mtu = 1500

        setTunnelNetworkSettings(settings) { [weak self] error in
            if let error = error {
                completionHandler(error)
                return
            }
            self?.pumpLoopbackPackets()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        isStopping = true
        completionHandler()
    }

    private func pumpLoopbackPackets() {
        guard !isStopping else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self = self, !self.isStopping else { return }
            guard !packets.isEmpty else {
                // 空批次直接停止递归，防止隧道断开期 CPU 空转
                return
            }
            let fakeIp = self.fakeIpValue
            let devIp = self.deviceIpValue
            var replyPackets: [Data] = []
            var replyProtocols: [NSNumber] = []
            replyPackets.reserveCapacity(packets.count)
            replyProtocols.reserveCapacity(packets.count)

            for i in packets.indices where protocols[i].int32Value == AF_INET && packets[i].count >= 20 {
                var pkt = packets[i]
                let matched = pkt.withUnsafeMutableBytes { rawBuf -> Bool in
                    guard rawBuf.count >= 20, let base = rawBuf.baseAddress else { return false }
                    let bytes = base.assumingMemoryBound(to: UInt8.self)
                    let version = bytes[0] >> 4
                    let ihl = Int(bytes[0] & 0x0F) * 4
                    let totalLen = (Int(bytes[2]) << 8) | Int(bytes[3])
                    guard version == 4, ihl >= 20, totalLen >= ihl, totalLen <= rawBuf.count else {
                        return false
                    }
                    let src = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
                    let dst = (UInt32(bytes[16]) << 24) | (UInt32(bytes[17]) << 16) | (UInt32(bytes[18]) << 8) | UInt32(bytes[19])
                    // 仅回环本机 10.7.0.2 <-> 10.7.0.1 数据包，其余无关 IPv6/mDNS/广播一律丢弃防止回环风暴
                    if (src == devIp && dst == fakeIp) || (src == fakeIp && dst == devIp) {
                        for k in 0..<4 {
                            let tmp = bytes[12 + k]
                            bytes[12 + k] = bytes[16 + k]
                            bytes[16 + k] = tmp
                        }
                        return true
                    }
                    return false
                }
                if matched {
                    replyPackets.append(pkt)
                    replyProtocols.append(protocols[i])
                }
            }

            if !replyPackets.isEmpty {
                self.packetFlow.writePackets(replyPackets, withProtocols: replyProtocols)
            }
            self.pumpLoopbackPackets()
        }
    }

    private static func ipToUInt32(_ ipString: String) -> UInt32 {
        let parts = ipString.split(separator: ".")
        guard parts.count == 4,
              let b1 = UInt32(parts[0]),
              let b2 = UInt32(parts[1]),
              let b3 = UInt32(parts[2]),
              let b4 = UInt32(parts[3]) else {
            return 0
        }
        return (b1 << 24) | (b2 << 16) | (b3 << 8) | b4
    }
}
