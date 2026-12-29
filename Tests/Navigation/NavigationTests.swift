import UIKit
import XCTest

final class NavigationTests: XCTestCase {
    @MainActor
    func testHistoryCategoriesAndSources() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-testNavigation", "-AppleLanguages", "(zh-Hans)", "-showHistory", "YES"]
        app.launch()
        func tap(_ element: XCUIElement) throws {
            guard element.waitForExistence(timeout: 10) else {
                XCTFail("没有找到 \(element)")
                throw NSError(domain: "NavigationTests", code: 1)
            }
            element.tap()
        }
        func back() throws { try tap(app.navigationBars.buttons.firstMatch) }
        func capture(_ name: String) {
            let attachment = XCTAttachment(
                data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let buttons = app.buttons
        func card(_ name: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name)).firstMatch
        }
        try tap(buttons["收藏与历史"])
        for title in ["本机短片甲", "本机短片乙"] {
            try tap(buttons[title])
            XCTAssertTrue(app.navigationBars["影片详情"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
            try back()
            XCTAssertTrue(app.navigationBars["收藏与历史"].waitForExistence(timeout: 5))
        }
        try tap(app.segmentedControls.buttons["我的收藏"])
        try tap(buttons["本机短片甲"])
        XCTAssertTrue(app.navigationBars["影片详情"].waitForExistence(timeout: 5))
        try back()
        try back()
        XCTAssertTrue(card("首页推荐").waitForExistence(timeout: 5))
        try tap(buttons["热播电影"])
        try tap(buttons["热播剧集"])
        XCTAssertTrue(card("剧集专栏").waitForExistence(timeout: 5))
        // Check again after the slow movie response had time to arrive.
        Thread.sleep(forTimeInterval: 1.6)
        XCTAssertTrue(card("剧集专栏").exists)
        XCTAssertFalse(card("电影专栏").exists)
        XCTAssertFalse(card("首页推荐").exists)
        capture("home-drama")
        try tap(buttons["热播电影"])
        XCTAssertTrue(card("电影专栏").waitForExistence(timeout: 5))
        try tap(app.tabBars.buttons["设置"])
        try tap(buttons["片源"])
        try tap(buttons["使用点播 订阅乙"])
        XCTAssertTrue(buttons["当前点播 订阅乙"].waitForExistence(timeout: 3))
        capture("sources-vod")
        try tap(buttons["展开 订阅乙"])
        XCTAssertTrue(buttons["乙剧场"].waitForExistence(timeout: 3))
        try tap(buttons["收起 订阅乙"])
        XCTAssertTrue(buttons["展开 订阅乙"].waitForExistence(timeout: 3))
        XCTAssertFalse(buttons["乙剧场"].exists)
        try tap(app.segmentedControls.buttons["直播"])
        XCTAssertTrue(buttons["当前直播 订阅甲"].waitForExistence(timeout: 3))
        capture("sources-live")
        try tap(buttons["使用直播 订阅乙"])
        try tap(app.segmentedControls.buttons["点播"])
        try tap(buttons["使用点播 订阅甲"])
        try tap(app.segmentedControls.buttons["直播"])
        XCTAssertTrue(buttons["当前直播 订阅乙"].waitForExistence(timeout: 3))
        app.terminate()
        app.launchArguments.append("-restoreNavigation")
        app.launch()
        try tap(app.tabBars.buttons["设置"])
        try tap(buttons["片源"])
        XCTAssertTrue(buttons["当前点播 订阅甲"].waitForExistence(timeout: 3))
        try tap(app.segmentedControls.buttons["直播"])
        XCTAssertTrue(buttons["当前直播 订阅乙"].waitForExistence(timeout: 3))
    }

    @MainActor
    func testAVPlayerPortrait() throws { try checkPlayerControls(engine: "avplayer", landscape: false) }

    @MainActor
    func testAVPlayerLandscape() throws { try checkPlayerControls(engine: "avplayer", landscape: true) }

    @MainActor
    func testMPVPortrait() throws { try checkPlayerControls(engine: "mpv", landscape: false) }

    @MainActor
    func testMPVLandscape() throws { try checkPlayerControls(engine: "mpv", landscape: true) }

    @MainActor
    private func checkPlayerControls(engine: String, landscape: Bool) throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = [
            "-testNavigation", "-player.engine", engine,
            "-AppleLanguages", "(zh-Hans)", "-showHistory", "YES",
        ]
        app.launchArguments.append(engine == "avplayer" ? "-testVideoOnlySample" : "-offlineAudio")
        app.launch()
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }

        func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(element.waitForExistence(timeout: 10), "未找到 \(element)", file: file, line: line)
            element.tap()
        }

        let pause = app.buttons["暂停"]
        let play = app.buttons["播放"]
        func pauseAtEdge() {
            XCTAssertTrue(pause.waitForExistence(timeout: 20), "\(engine) 未进入播放状态")
            pause.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
            XCTAssertTrue(play.waitForExistence(timeout: 5), "\(engine) 边缘点按未暂停")
        }

        let progress = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "播放进度")).firstMatch
        func elapsedSeconds() throws -> Int {
            let value = try XCTUnwrap(progress.value as? String)
            let clock = try XCTUnwrap(value.split(separator: "，").first)
            let parts = try clock.split(separator: ":").map { try XCTUnwrap(Int($0)) }
            XCTAssertEqual(parts.count, 2, "本机短片的播放时间格式异常 \(value)")
            return parts.reduce(0) { $0 * 60 + $1 }
        }

        tap(app.buttons["收藏与历史"])
        tap(app.buttons["本机短片甲"])
        XCTAssertTrue(app.navigationBars["影片详情"].waitForExistence(timeout: 5))
        tap(
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "续播", "00:08"))
                .firstMatch)
        pauseAtEdge()
        let clock = app.staticTexts["系统时间"]
        XCTAssertFalse(clock.exists, "竖屏不应显示全屏时钟")

        // Enter in portrait so the detail poster cannot push the resume button off-screen.
        if landscape { XCUIDevice.shared.orientation = .landscapeLeft }
        XCTAssertTrue(app.buttons[landscape ? "切换竖屏" : "切换横屏"].waitForExistence(timeout: 5))
        let menu = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "播放内核")).firstMatch
        XCTAssertEqual(menu.value as? String, engine == "mpv" ? "mpv" : "AVPlayer", "实际播放内核与指定内核不符")
        XCTAssertTrue(progress.waitForExistence(timeout: 5), "没有可读的播放进度")
        let held = try elapsedSeconds()
        Thread.sleep(forTimeInterval: 1.25)
        XCTAssertEqual(try elapsedSeconds(), held, "暂停后进度仍在变化")

        if landscape {
            tap(app.buttons["选集"])
        } else {
            tap(app.buttons["取消收藏"])
            tap(app.buttons["收藏"])
        }
        tap(app.buttons["正序"])
        XCTAssertTrue(app.buttons["倒序"].waitForExistence(timeout: 3))
        let first = app.buttons["第1集"]
        let last = app.buttons["第3集"]
        XCTAssertTrue(first.isSelected, "排序改变了当前集")
        XCTAssertTrue(
            last.frame.minY < first.frame.minY
                || (last.frame.minY == first.frame.minY && last.frame.minX < first.frame.minX))
        tap(app.buttons["倒序"])
        if landscape { tap(app.buttons["完成"]) }
        tap(menu)
        tap(app.buttons["播放信息"])
        XCTAssertTrue(app.staticTexts["播放信息"].waitForExistence(timeout: 3))
        tap(app.buttons["完成"])
        XCTAssertTrue(play.waitForExistence(timeout: 3))
        XCTAssertEqual(try elapsedSeconds(), held, "浏览选集和播放信息时进度发生变化")

        play.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
        Thread.sleep(forTimeInterval: 1.5)
        pauseAtEdge()
        XCTAssertGreaterThan(try elapsedSeconds(), held, "恢复播放后进度没有前进")

        if landscape {
            XCTAssertTrue(clock.waitForExistence(timeout: 5))
            let next = app.buttons["下一集"]
            XCTAssertEqual(next.frame.width, 56, accuracy: 1)
            XCTAssertEqual(next.frame.height, 52, accuracy: 1)
            let edge = next.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
            if engine == "mpv" { edge.doubleTap() } else { edge.tap() }
            XCTAssertTrue(pause.waitForExistence(timeout: 20), "切集后没有开始播放")
            XCTAssertTrue(app.staticTexts["第2集"].exists, "下一集边缘点按未生效或连点跳集")

            let stayPaused = engine == "mpv"
            if stayPaused { pauseAtEdge() }
            let before = try elapsedSeconds()
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 3) || app.state == .runningBackgroundSuspended)
            app.activate()
            XCTAssertTrue((stayPaused ? play : pause).waitForExistence(timeout: 10))
            let returned = try elapsedSeconds()
            Thread.sleep(forTimeInterval: 1.5)
            if stayPaused {
                XCTAssertEqual(try elapsedSeconds(), before, "返回前台后意外取消暂停")
            } else {
                XCTAssertGreaterThan(try elapsedSeconds(), returned, "返回前台后进度没有前进")
                pauseAtEdge()
            }
        }

        let close = app.buttons["关闭播放器"]
        XCTAssertTrue(close.isHittable, "返回按钮不可点击")
        if !landscape {
            play.tap()
            XCTAssertTrue(pause.waitForExistence(timeout: 3))
        }
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["影片详情"].waitForExistence(timeout: 5), "关闭后没有返回详情页")
        XCTAssertFalse(close.exists, "关闭后仍显示播放器")
    }
}
