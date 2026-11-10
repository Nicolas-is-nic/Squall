import XCTest
@testable import Squall

// MARK: - 遥测仓库单测（M-T3；spec §8：环形缓冲截断 + payload 解析与降级判定）

final class TelemetryStoreTests: XCTestCase {

    // MARK: 环形缓冲

    func test环形缓冲超容量截断保留最新() {
        var series: [Double] = []
        for i in 0..<TelemetryStore.capacity {
            series = TelemetryStore.appendCapped(series, value: Double(i))
        }
        XCTAssertEqual(series.count, TelemetryStore.capacity)
        // 再推一个：最旧出队，容量不变，头部是次旧
        series = TelemetryStore.appendCapped(series, value: 999)
        XCTAssertEqual(series.count, TelemetryStore.capacity, "容量恒定")
        XCTAssertEqual(series.first, 1, "最旧（0）被移除")
        XCTAssertEqual(series.last, 999, "最新在尾")
    }

    func test环形缓冲未满容量不截断() {
        var series: [Int] = []
        for i in 0..<10 {
            series = TelemetryStore.appendCapped(series, value: i)
        }
        XCTAssertEqual(series, Array(0..<10), "未满容量原样保留")
    }

    // MARK: payload 解析与降级判定

    func test正常样本解析全字段() {
        let s = TelemetryStore.parseSample([
            "cpu_pct": 37.5, "mem_used_mb": 2140, "mem_total_mb": 8192, "err": NSNull()])
        XCTAssertEqual(s.cpuPct, 37.5)
        XCTAssertEqual(s.memUsedMb, 2140)
        XCTAssertEqual(s.memTotalMb, 8192)
        XCTAssertNil(s.err, "err 为 NSNull 视为无错")
    }

    func test首帧无CPU基准字段缺省() {
        // Rust 首帧只发内存：cpu_pct 为 null
        let s = TelemetryStore.parseSample([
            "cpu_pct": NSNull(), "mem_used_mb": 2140, "mem_total_mb": 8192, "err": NSNull()])
        XCTAssertNil(s.cpuPct, "cpu_pct null → nil（UI 显示 —）")
        XCTAssertEqual(s.memUsedMb, 2140)
    }

    func test错误样本只带err() {
        for err in ["unsupported", "timeout", "closed", "panic"] {
            let s = TelemetryStore.parseSample(["err": err])
            XCTAssertNil(s.cpuPct)
            XCTAssertNil(s.memUsedMb)
            XCTAssertEqual(s.err, err, "降级原因透传: \(err)")
        }
    }

    func test空payload全缺省() {
        let s = TelemetryStore.parseSample([:])
        XCTAssertNil(s.cpuPct)
        XCTAssertNil(s.memTotalMb)
        XCTAssertNil(s.err)
    }

    // MARK: 事件信封版本告警（D6 第三层）

    func test事件信封版本常量为3() {
        XCTAssertEqual(ScEvent.contractVer, 3, "与 schema ver 及 Rust emit_event 同步")
    }
}
