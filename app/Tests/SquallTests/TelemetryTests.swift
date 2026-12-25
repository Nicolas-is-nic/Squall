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

    // MARK: 磁盘帧（ver 4）

    func test磁盘项解析与单位换算() {
        let item: [String: Any] = ["mount": "/data", "fs": "/dev/sdb1",
                                   "total_kb": 524288000, "avail_kb": 398458880]
        let disk = TelemetryStore.parseDisk(item)
        XCTAssertEqual(disk?.mount, "/data")
        XCTAssertEqual(disk?.fs, "/dev/sdb1")
        XCTAssertEqual(disk?.usageText, "380.0G/500.0G")
        // 水位 = 1 - avail/total，保留块不影响口径
        XCTAssertEqual(disk?.usedFraction ?? 0, 0.2400, accuracy: 0.001)
    }

    func test磁盘项缺字段或零总量被丢弃() {
        XCTAssertNil(TelemetryStore.parseDisk(["mount": "/", "fs": "/dev/a"]))       // 缺 total
        XCTAssertNil(TelemetryStore.parseDisk(["fs": "/dev/a", "total_kb": 10]))     // 缺 mount
        XCTAssertNil(TelemetryStore.parseDisk(["mount": "/", "fs": "x", "total_kb": 0]))  // 总量 0
    }

    func test磁盘单位收敛() {
        XCTAssertEqual(DiskUsage.sizeText(0), "0K")
        XCTAssertEqual(DiskUsage.sizeText(512), "512K")
        XCTAssertEqual(DiskUsage.sizeText(2048), "2M")
        XCTAssertEqual(DiskUsage.sizeText(8 * 1024 * 1024), "8.0G")
        XCTAssertEqual(DiskUsage.sizeText(3 * 1024 * 1024 * 1024), "3.0T")
    }

    // MARK: 事件信封版本告警（D6 第三层）

    func test事件信封版本常量为5() {
        XCTAssertEqual(ScEvent.contractVer, 5, "与 schema ver 及 Rust emit_event 同步")
    }

    func test第5版测试结果事件解析() {
        let json = #"{"ver":5,"type":"ssh_test_result","payload":{"request_id":"r1","ok":true,"elapsed_ms":12}}"#
        let event = ScEvent.parse(json)
        XCTAssertEqual(event?.ver, 5)
        XCTAssertEqual(event?.type, "ssh_test_result")
        XCTAssertEqual(event?.payload["request_id"] as? String, "r1")
    }

    /// 保留第 4 版无诊断字段的兼容样例：解析不丢弃事件，诊断缺失由调用方回退旧提示。
    func test第4版无诊断事件保持兼容解析() {
        let json = #"{"ver":4,"type":"session_closed","payload":{"reason":"error","code":2002}}"#
        let event = ScEvent.parse(json)
        XCTAssertNotNil(event, "旧版本信封不硬拒")
        XCTAssertEqual(event?.ver, 4)
        XCTAssertEqual(event?.type, "session_closed")
        XCTAssertNil(SshTestDiagnostic.parse(event?.payload["diagnostic"]))
        XCTAssertEqual(L10n.sessionErrorText(code: 2002, message: "旧版原始说明"),
                       L10n.t("ssh.error.keyUnsupported"))
    }
}
