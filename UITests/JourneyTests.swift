import XCTest

/// Весь путь человека: вход через страницу сервера, папки, автозагрузка фото. Нужен сервер из tools/server.sh.
final class JourneyTests: XCTestCase {
    private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func tapFirst(_ queries: [XCUIElement], _ what: String, wait: TimeInterval = 30) {
        let end = Date(timeIntervalSinceNow: wait)
        while Date() < end {
            // Системное «Сохранить пароль?» закрывает страницу
            for screen in [XCUIApplication(), XCUIApplication(bundleIdentifier: "com.apple.springboard")] where screen.buttons["Not Now"].exists {
                screen.buttons["Not Now"].tap()
            }
            if let found = queries.first(where: { $0.exists && $0.isHittable }) { return found.tap() }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        }
        snap("нет кнопки \(what)")
        XCTFail("Нет кнопки: \(what)")
    }

    func testJourney() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()

        // Вход
        let address = app.textFields.firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 20))
        address.tap()
        address.typeText("http://127.0.0.1:8088")
        app.buttons["Продолжить"].tap()
        tapFirst([app.buttons["Всё равно войти"]], "Всё равно войти")
        let web = app.webViews
        XCTAssertTrue(web.firstMatch.waitForExistence(timeout: 40))
        tapFirst([web.buttons["Войти"], web.buttons["Log in"], web.links["Войти"], web.links["Log in"]], "страница входа", wait: 60)
        let user = web.textFields.firstMatch
        XCTAssertTrue(user.waitForExistence(timeout: 40))
        user.tap()
        user.typeText("tester")
        let password = web.secureTextFields.firstMatch
        password.tap()
        password.typeText("Test-pass-9812\n")
        snap("10-login-page")
        tapFirst([web.buttons["Разрешить доступ"], web.buttons["Предоставить доступ"], web.buttons["Grant access"]], "разрешить доступ", wait: 60)

        // Файлы
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 40))
        snap("11-signed-in")
        app.staticTexts["Работа"].tap()
        XCTAssertTrue(app.staticTexts["report-1.txt"].waitForExistence(timeout: 20))
        app.staticTexts["report-1.txt"].tap()
        sleep(4)
        snap("12-preview")
        tapFirst([app.buttons["Готово"], app.buttons["Done"], app.navigationBars.buttons.firstMatch], "закрыть просмотр")

        // Автозагрузка: включаем и сразу сворачиваем приложение, дальше фото должна отправить iOS
        app.tabBars.buttons["Фото"].tap()
        app.staticTexts["Включить автозагрузку"].tap()
        let toggle = app.switches.firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap()
        tapFirst([app.buttons["Все фото с iPhone"]], "Все фото с iPhone")
        tapFirst([system.buttons["Allow Full Access"], system.buttons["Разрешить полный доступ"], app.buttons["Allow Full Access"]], "доступ к фото")
        sleep(1)
        XCUIDevice.shared.press(.home)
        sleep(45)
        app.activate()
        let done = app.staticTexts["6"].waitForExistence(timeout: 60)
        snap("13-auto-upload")
        XCTAssertTrue(done, "Отправлены не все 6 фото")
    }
}
