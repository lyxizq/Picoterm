import Foundation
import PicotermCore

enum UploadPreflightChecks {
    static func run() -> Int {
        print("UploadPreflightChecks:")
        var f = 0

        // 远端不存在 / 空文件 → 直接写
        f += check(UploadPreflight.plan(remoteSize: nil, localSize: 100, allowResume: true, prefixMatches: { _ in false }) == .fresh,
                   "no remote file is fresh")
        f += check(UploadPreflight.plan(remoteSize: 0, localSize: 100, allowResume: true, prefixMatches: { _ in false }) == .fresh,
                   "empty remote file is fresh")

        // 远端更小 + 开头一致 → 续传
        f += check(UploadPreflight.plan(remoteSize: 40, localSize: 100, allowResume: true, prefixMatches: { $0 == 40 }) == .resume(40),
                   "matching prefix resumes at remote size")

        // 远端更小 + 开头不一致（另一个更小的同名文件）→ 必须问，不得拼接
        f += check(UploadPreflight.plan(remoteSize: 40, localSize: 100, allowResume: true, prefixMatches: { _ in false }) == .overwrite,
                   "different smaller same-name file is overwrite, never resume")

        // 不允许续传（本地编辑回传）→ 一律按覆盖处理
        f += check(UploadPreflight.plan(remoteSize: 40, localSize: 100, allowResume: false, prefixMatches: { _ in true }) == .overwrite,
                   "allowResume=false never resumes")

        // 远端不比本地小 → 整体覆盖
        f += check(UploadPreflight.plan(remoteSize: 100, localSize: 100, allowResume: true, prefixMatches: { _ in true }) == .overwrite,
                   "equal size is overwrite")
        f += check(UploadPreflight.plan(remoteSize: 150, localSize: 100, allowResume: true, prefixMatches: { _ in true }) == .overwrite,
                   "larger remote is overwrite")

        // 采样区间
        f += check(UploadPreflight.sampleRanges(length: 0, limit: 64).isEmpty, "zero length has no ranges")
        f += check(UploadPreflight.sampleRanges(length: 10, limit: 64) == [.init(offset: 0, length: 10)], "short prefix compared whole")
        f += check(UploadPreflight.sampleRanges(length: 200, limit: 64) == [.init(offset: 0, length: 64), .init(offset: 136, length: 64)], "long prefix compares head and tail")
        f += check(UploadPreflight.sampleRanges(length: 64, limit: 64) == [.init(offset: 0, length: 64)], "exactly limit compared whole")

        return f
    }
}
