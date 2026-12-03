import Foundation

/// 上传落点判定（纯逻辑；TransferRunner 在传输连接上取样后调用）。
/// 旧口径「远端比本地小 = 上次没传完」并不成立：服务器上是另一个更小的同名文件时，
/// seek 到远端长度续写会把两个文件拼成一个损坏文件（2026-12-03 真实栈探针复现）
public enum UploadPreflight {
    public enum Plan: Equatable, Sendable {
        /// 远端不存在或为空：直接整体写入
        case fresh
        /// 远端是本文件上次中断的前缀：从 offset 续写
        case resume(UInt64)
        /// 远端已有内容且不是可续传的断点：确认后整体覆盖
        case overwrite
    }

    /// - remoteSize: 远端不存在传 nil
    /// - prefixMatches: 远端开头 length 字节是否与本文件开头一致
    public static func plan(remoteSize: UInt64?, localSize: UInt64, allowResume: Bool,
                            prefixMatches: (UInt64) -> Bool) -> Plan {
        guard let remoteSize, remoteSize > 0 else { return .fresh }
        if allowResume, remoteSize < localSize, prefixMatches(remoteSize) {
            return .resume(remoteSize)
        }
        return .overwrite
    }

    /// 前缀比对的采样区间：前 limit 字节 + 尾部 limit 字节（长度不超过 limit 时整段）；
    /// 大文件不读中段，同格式的另一个文件（日志/轮转包）也能靠尾部区分开
    public static func sampleRanges(length: UInt64, limit: UInt64) -> [ByteRange] {
        guard length > 0, limit > 0 else { return [] }
        if length <= limit { return [ByteRange(offset: 0, length: length)] }
        return [ByteRange(offset: 0, length: limit), ByteRange(offset: length - limit, length: limit)]
    }

    public struct ByteRange: Equatable, Sendable {
        public let offset: UInt64
        public let length: UInt64

        public init(offset: UInt64, length: UInt64) {
            self.offset = offset
            self.length = length
        }
    }
}
