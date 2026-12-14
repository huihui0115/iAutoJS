//
//  PacketTunnelProvider.swift
//  TunnelProv — iAutoJS 单包内置 10.7.0.1 本机瞬时自回环虚拟网卡扩展
//  仅路由 10.7.0.0/24 本地网段，零外网流量，激活完成后自动断开让位给业务代理 VPN
//

import Darwin
import Foundation
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var tunnelDeviceIp: String = "10.7.0.0"
    private var tunnelFakeIp: String = "10.7.0.1"
    private var tunnelSubnetMask: String = "255.255.255.0"

    private var deviceIpValue: UInt32 = 0
    private var fakeIpValue: UInt32 = 0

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

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: tunnelDeviceIp)
        let ipv4 = NEIPv4Settings(addresses: [tunnelDeviceIp], subnetMasks: [tunnelSubnetMask])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: tunnelDeviceIp, subnetMask: tunnelSubnetMask)]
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
        completionHandler()
    }

    private func pumpLoopbackPackets() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self = self else { return }
            let fakeIp = self.fakeIpValue
            let devIp = self.deviceIpValue
            var outPackets = packets

            for i in outPackets.indices where protocols[i].int32Value == AF_INET && outPackets[i].count >= 20 {
                outPackets[i].withUnsafeMutableBytes { rawBuf in
                    guard rawBuf.count >= 20, let base = rawBuf.baseAddress else { return }
                    let bytes = base.assumingMemoryBound(to: UInt8.self)
                    let src = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
                    let dst = (UInt32(bytes[16]) << 24) | (UInt32(bytes[17]) << 16) | (UInt32(bytes[18]) << 8) | UInt32(bytes[19])
                    // 按单字节安全成对互换 src (10.7.0.0) 与 dst (10.7.0.1)，彻底免疫 ARM64 未对齐指针异常且 16 位反码校验和恒等不变
                    if (src == devIp && dst == fakeIp) || (src == fakeIp && dst == devIp) {
                        for k in 0..<4 {
                            let tmp = bytes[12 + k]
                            bytes[12 + k] = bytes[16 + k]
                            bytes[16 + k] = tmp
                        }
                    }
                }
            }

            self.packetFlow.writePackets(outPackets, withProtocols: protocols)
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
