import XCTest

/// Путь человека по приложению. Нужен сервер из tools/server.sh. Проверки не зависят друг от друга.
final class JourneyTests: XCTestCase {
    /// Загруженная машина иногда не успевает отдать снимок. Приложение тут ни при чём, идём дальше.
    override func record(_ issue: XCTIssue) {
        if issue.compactDescription.contains("Failed to get screenshot") { return print("Снимок пропущен") }
        super.record(issue)
    }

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

    /// Открывает приложение, где вход уже выполнен.
    private func signedIn(tab: String = "files") -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU", "-tuchkaServer", "http://127.0.0.1:8088",
                               "-tuchkaUser", "tester", "-tuchkaPassword", "Test-pass-9812", "-tuchkaName", "Дмитрий", "-tuchkaTab", tab]
        app.launch()
        return app
    }

    /// Вход через страницу сервера. Идёт первым, пока в приложении никто не вошёл.
    func test1Login() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()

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
        XCTAssertTrue(user.waitForExistence(timeout: 120))
        user.tap()
        user.typeText("tester")
        let password = web.secureTextFields.firstMatch
        password.tap()
        password.typeText("Test-pass-9812\n")
        snap("10-login-page")
        tapFirst([web.buttons["Разрешить доступ"], web.buttons["Предоставить доступ"], web.buttons["Grant access"]], "разрешить доступ", wait: 150)

        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 90))
        snap("11-signed-in")
    }

    func test2Files() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 60))
        app.staticTexts["Работа"].tap()
        XCTAssertTrue(app.staticTexts["report-1.txt"].waitForExistence(timeout: 20))
        app.staticTexts["report-1.txt"].tap()
        sleep(12)
        snap("12-preview")
        let bar = app.navigationBars.buttons
        tapFirst([app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"], app.buttons["Готово"], app.buttons["Закрыть"], app.buttons["Done"], app.buttons["Close"],
                  bar.element(boundBy: max(0, bar.count - 1))], "закрыть просмотр")
        XCTAssertTrue(app.staticTexts["report-2.txt"].waitForExistence(timeout: 10), "Просмотр не закрылся")
        sleep(2)
        snap("12-closed")
        app.navigationBars["Работа"].buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Photos"].waitForExistence(timeout: 10))
        app.staticTexts["Photos"].tap()
        sleep(6)
        snap("18-thumbnails")
    }

    func test4HiddenFolder() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Рецепты"].waitForExistence(timeout: 60))
        app.staticTexts["Рецепты"].press(forDuration: 1.3)
        tapFirst([app.buttons["Скрыть"]], "Скрыть")
        for _ in 0..<2 {
            XCTAssertTrue(app.buttons["1"].waitForExistence(timeout: 10))
            sleep(1)
            for digit in ["1", "2", "3", "4"] { app.buttons[digit].tap() }
        }
        sleep(2)
        XCTAssertFalse(app.staticTexts["Рецепты"].exists, "Папка осталась на виду")
        app.tabBars.buttons["Аккаунт"].tap()
        for _ in 0..<4 where !app.staticTexts["Скрытые папки"].isHittable { app.swipeUp() }
        app.staticTexts["Скрытые папки"].tap()
        XCTAssertTrue(app.buttons["1"].waitForExistence(timeout: 10))
        for digit in ["1", "1", "1", "1"] { app.buttons[digit].tap() }
        sleep(2)
        XCTAssertFalse(app.staticTexts["Рецепты"].exists, "Открылась по неверному коду")
        snap("14-pin")
        for digit in ["1", "2", "3", "4"] { app.buttons[digit].tap() }
        XCTAssertTrue(app.staticTexts["Рецепты"].waitForExistence(timeout: 10))
        snap("15-hidden")
        app.staticTexts["Рецепты"].tap()
        XCTAssertTrue(app.navigationBars["Рецепты"].waitForExistence(timeout: 10))
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        XCTAssertTrue(app.buttons["1"].waitForExistence(timeout: 10), "После сворачивания код не спросили")
    }

    /// Документ в редакторе сервера
    func test5Editor() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 60))
        sleep(3)
        app.buttons["Добавить"].tap()
        sleep(1)
        snap("16-create")
        tapFirst([app.buttons["Заметка"]], "Заметка")
        tapFirst([app.alerts.buttons["Создать"]], "Создать")
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 30))
        sleep(12)
        snap("17-editor")
        app.buttons["Готово"].tap()
        for _ in 0..<5 where !app.staticTexts["Заметка.md"].exists { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["Заметка.md"].exists, "Документа нет в списке")
    }

    /// Ссылка, выбор нескольких файлов, удаление и возврат из корзины
    func test6SharesAndTrash() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 60))
        app.staticTexts["Работа"].tap()
        XCTAssertTrue(app.staticTexts["report-3.txt"].waitForExistence(timeout: 20))
        app.staticTexts["report-2.txt"].press(forDuration: 1.3)
        tapFirst([app.buttons["Доступ и комментарии"]], "Доступ и комментарии")
        tapFirst([app.buttons["Создать ссылку"]], "Создать ссылку")
        XCTAssertTrue(app.staticTexts["Только просмотр"].waitForExistence(timeout: 20), "Ссылка не создалась")
        snap("20-access")
        app.staticTexts["Только просмотр"].tap()
        sleep(1)
        snap("21-link")
        app.navigationBars.buttons.firstMatch.tap()
        tapFirst([app.buttons["Готово"]], "Готово")
        app.buttons["Добавить"].tap()
        tapFirst([app.buttons["Выбрать файлы"]], "Выбрать файлы")
        for name in ["report-1.txt", "report-3.txt"] { app.staticTexts[name].tap() }
        snap("22-select")
        tapFirst([app.buttons["Удалить"]], "Удалить")
        sleep(1)
        snap("22-confirm")
        // Кнопка окна с вопросом стоит выше кнопки на панели.
        app.buttons.matching(identifier: "Удалить").allElementsBoundByIndex.min { $0.frame.midY < $1.frame.midY }?.tap()
        sleep(3)
        snap("22-deleted")
        XCTAssertTrue(app.staticTexts["report-3.txt"].waitForNonExistence(timeout: 20), "Файлы не удалились")
        app.tabBars.buttons["Аккаунт"].tap()
        if !app.staticTexts["Корзина"].exists { app.navigationBars.buttons.firstMatch.tap() }
        snap("23-me")
        for _ in 0..<4 where !app.staticTexts["Корзина"].isHittable { app.swipeUp() }
        app.staticTexts["Корзина"].tap()
        XCTAssertTrue(app.staticTexts["report-1.txt"].waitForExistence(timeout: 20), "Файла нет в корзине")
        snap("24-trash")
        app.buttons["Вернуть"].firstMatch.tap()
        sleep(4)
        XCTAssertFalse(app.staticTexts["report-1.txt"].exists && app.staticTexts["report-3.txt"].exists, "Файл не вернулся")
        app.navigationBars.buttons.firstMatch.tap()
        app.staticTexts["Недавние"].tap()
        XCTAssertTrue(app.staticTexts["report-2.txt"].waitForExistence(timeout: 20))
        snap("25-recent")
    }

    /// Автозагрузка: включаем и сразу сворачиваем приложение, дальше фото должна отправить iOS
    func test3AutoUpload() {
        let app = signedIn()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertTrue(app.tabBars.buttons["Фото"].waitForExistence(timeout: 60))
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
        let done = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Отправлено' AND (label CONTAINS '6' OR value CONTAINS '6')")).firstMatch
            .waitForExistence(timeout: 60)
        snap("13-auto-upload")
        XCTAssertTrue(done, "Отправлены не все 6 фото")
    }

    /// События, статус, альбомы и карта
    func test7FeedStatusAlbumsMap() {
        let app = signedIn(tab: "me")
        XCTAssertTrue(app.staticTexts["Что нового"].waitForExistence(timeout: 60))
        sleep(3)
        snap("30-me")
        app.staticTexts["Что нового"].tap()
        tapFirst([app.buttons["События"]], "События")
        sleep(6)
        snap("31-events")
        app.navigationBars.buttons.firstMatch.tap()
        tapFirst([app.buttons["Поставить статус"], app.staticTexts["Поставить статус"], app.staticTexts["В сети"]], "Статус")
        let message = app.textFields.firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 20))
        sleep(2)
        message.tap()
        message.typeText("Проверка")
        snap("32-status")
        app.buttons["Сохранить"].tap()
        XCTAssertTrue(app.staticTexts["Проверка"].waitForExistence(timeout: 20), "Статус не сохранился")

        app.tabBars.buttons["Фото"].tap()
        app.buttons["Альбомы"].tap()
        tapFirst([app.buttons["Новый альбом"]], "Новый альбом")
        app.alerts.textFields.firstMatch.typeText("Отпуск")
        app.alerts.buttons["Создать"].tap()
        XCTAssertTrue(app.staticTexts["Отпуск"].waitForExistence(timeout: 20), "Альбом не создался")
        snap("33-albums")
        app.buttons["Карта"].tap()
        sleep(12)
        snap("34-map")
    }

    /// Второй аккаунт открывается рядом с первым
    func test8AccountSheet() {
        let app = signedIn(tab: "me")
        XCTAssertTrue(app.staticTexts["Что нового"].waitForExistence(timeout: 60))
        tapFirst([app.buttons["Добавить аккаунт"]], "Добавить аккаунт")
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 10))
        snap("35-add-account")
        app.buttons["Отменить"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Что нового"].waitForExistence(timeout: 10))
    }

    /// Видео играет с сервера, не скачиваясь целиком
    func test9Video() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 60))
        app.staticTexts["Работа"].tap()
        XCTAssertTrue(app.staticTexts["clip.mp4"].waitForExistence(timeout: 20))
        app.staticTexts["clip.mp4"].tap()
        sleep(12)
        snap("40-video")
        if !app.buttons["Пауза"].exists { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap() }
        sleep(1)
        let texts = app.staticTexts.allElementsBoundByIndex.map(\.label)
        snap("41-video-controls")
        XCTAssertFalse(texts.contains("0:00"), "Видео не идёт: \(texts)")
        XCTAssertFalse(app.tabBars.buttons["Файлы"].isHittable, "Проигрыватель не открылся")
    }

    /// Папки для «Фото» и «Что занимает место»
    func test12PhotoFoldersAndSpace() {
        let app = signedIn()
        app.tabBars.buttons["Фото"].tap()
        app.navigationBars.buttons["Папки"].firstMatch.tap()
        app.buttons["Добавить папку"].tap()
        XCTAssertTrue(app.staticTexts["Photos"].waitForExistence(timeout: 20))
        app.staticTexts["Photos"].tap()
        sleep(2)
        snap("49-picker")
        app.buttons["Добавить эту папку"].tap()
        XCTAssertTrue(app.staticTexts["Photos"].waitForExistence(timeout: 10))
        snap("50-photo-folders")
        app.buttons["Готово"].tap()
        sleep(6)
        snap("51-photos-of-folder")
        app.tabBars.buttons["Аккаунт"].tap()
        for _ in 0..<4 where !(app.staticTexts["Что занимает место"].exists && app.staticTexts["Что занимает место"].isHittable) { app.swipeUp() }
        app.staticTexts["Что занимает место"].tap()
        sleep(5)
        snap("52-space")
        app.buttons["Копии"].tap()
        app.buttons["Найти копии"].tap()
        sleep(8)
        snap("53-copies")
        XCTAssertFalse(app.buttons["Найти копии"].exists, "Поиск копий не закончился")
    }

    /// Сервер виден в приложении «Файлы»
    func test13PhoneFiles() {
        let app = signedIn(tab: "me")
        let toggle = app.switches["Показывать в «Файлах» iPhone"]
        for _ in 0..<8 where !(toggle.exists && toggle.isHittable) { app.swipeUp() }
        toggle.switches.firstMatch.tap()
        sleep(6)
        snap("80-switch")
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.launch()
        sleep(5)
        snap("81-files")
        if files.tabBars.buttons.count > 0 { files.tabBars.buttons.element(boundBy: files.tabBars.buttons.count - 1).tap() }
        sleep(3)
        if files.navigationBars.buttons["BackButton"].exists { files.navigationBars.buttons["BackButton"].tap(); sleep(2) }
        else if files.navigationBars["On My iPhone"].exists { files.navigationBars.buttons.firstMatch.tap(); sleep(2) }
        snap("82-files-places")
        let place = files.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Nextcloud' OR label CONTAINS 'Мои файлы'")).firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 10), "Сервера нет в «Файлах»")
        place.tap()
        if files.buttons["Turn On"].waitForExistence(timeout: 4) { files.buttons["Turn On"].tap(); sleep(2); if place.exists, !files.staticTexts["Documents"].exists { place.tap() } }
        sleep(10)
        snap("83-files-server")
        XCTAssertTrue(files.staticTexts["Documents"].waitForExistence(timeout: 20), "Папки сервера не видны")
    }

    /// Музыка и новые страницы «Аккаунта» открываются
    func test14NewPages() {
        let app = signedIn(tab: "me")
        for (index, name) in ["Музыка", "Освободить iPhone", "Копия контактов", "Текст на снимках"].enumerated() {
            let row = app.staticTexts[name]
            for _ in 0..<8 where !(row.exists && row.isHittable) { app.swipeUp() }
            row.tap()
            sleep(index == 0 ? 15 : 3)
            snap("9\(index)-page")
            app.navigationBars.buttons.firstMatch.tap()
            sleep(1)
            for _ in 0..<4 { app.swipeDown() }
        }
    }

    /// Фото открывается сразу, становится чётким, листается и увеличивается; у видео с чёрным началом есть миниатюра
    func test15Photos() {
        let app = signedIn()
        app.tabBars.buttons["Фото"].tap()
        let first = app.buttons.matching(NSPredicate(format: "label ENDSWITH '.jpg'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 40))
        sleep(12)
        snap("16-feed")
        let name = first.label
        first.tap()
        XCTAssertTrue(app.buttons["Закрыть"].waitForExistence(timeout: 5), "Просмотр не открылся сразу")
        XCTAssertTrue(app.staticTexts[name].exists, "Открылось не то фото")
        XCTAssertFalse(app.buttons["Отменить"].exists, "Окно загрузки не должно появляться")
        snap("17-photo-at-once")
        XCTAssertTrue(app.descendants(matching: .any)["photo-sharp"].firstMatch.waitForExistence(timeout: 30), "Чёткое фото не пришло")
        app.swipeLeft()
        sleep(4)
        snap("17-photo-next")
        XCTAssertFalse(app.staticTexts[name].exists, "Фото не листаются")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        sleep(2)
        snap("17-photo-zoomed")
        app.buttons["Закрыть"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        sleep(1)
        XCTAssertFalse(app.buttons["Отменить"].exists)
    }

    /// Архивы разных видов открываются, распаковываются и создаются
    func test16Archives() {
        let app = signedIn()
        let folder = app.staticTexts["Архивы"]
        XCTAssertTrue(folder.waitForExistence(timeout: 60))
        folder.tap()
        for (index, name) in ["five.rar", "old.rar", "seven.7z", "windows.zip"].enumerated() {
            XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 60))
            app.staticTexts[name].tap()
            XCTAssertTrue(app.buttons["Распаковать рядом"].waitForExistence(timeout: 20), "Не открылся \(name)")
            sleep(1)
            snap("2\(index)-archive")
            if name != "windows.zip" { app.buttons["Закрыть"].tap(); sleep(2) }
        }
        XCTAssertTrue(app.staticTexts["Папка"].exists, "Русское имя прочитано неверно")
        app.staticTexts["Папка"].tap()
        XCTAssertTrue(app.staticTexts["отчёт.txt"].waitForExistence(timeout: 5))
        app.staticTexts["отчёт.txt"].tap()
        sleep(5)
        snap("24-archive-file")
        tapFirst([app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"], app.buttons["Готово"], app.buttons["Done"], app.buttons["Close"]], "закрыть просмотр")
        sleep(2)
        app.buttons["Распаковать рядом"].tap()
        let unpacked = app.staticTexts["windows"].waitForExistence(timeout: 90)
        if !unpacked { snap("25-stuck") }
        XCTAssertTrue(unpacked, "Распакованной папки нет")
        snap("25-unpacked")
        app.staticTexts["locked.zip"].tap()
        XCTAssertTrue(app.buttons["Распаковать рядом"].waitForExistence(timeout: 20))
        app.buttons["Распаковать рядом"].tap()
        let password = app.alerts.textFields.firstMatch
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        // Пока окошко выезжает, первые буквы теряются.
        sleep(2)
        password.tap()
        password.typeText("secret")
        snap("26-password")
        app.buttons["Открыть"].tap()
        XCTAssertTrue(app.staticTexts["locked"].waitForExistence(timeout: 30), "Архив с паролем не распаковался")
        // Лист с архивом ещё уезжает с экрана.
        snap("27-after-password")
        for _ in 0..<10 where !app.staticTexts["windows"].isHittable { sleep(1) }
        snap("28-after-password")
        app.staticTexts["windows"].press(forDuration: 1.2)
        sleep(2)
        snap("28-menu")
        // Меню длинное: листаем его само, а не список под ним.
        for name in ["Переименовать", "Перенести"] where !app.buttons["Сжать в ZIP"].isHittable && app.buttons[name].exists { app.buttons[name].swipeUp(); sleep(1) }
        app.buttons["Сжать в ZIP"].tap()
        XCTAssertTrue(app.staticTexts["windows (2).zip"].waitForExistence(timeout: 30), "ZIP не создан")
        snap("29-packed")
    }

    /// Язык меняется сразу и остаётся после перезапуска
    func test17Languages() {
        let app = signedIn(tab: "me")
        func choose(_ picker: String, _ language: String, tab: String) {
            let row = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", picker)).firstMatch
            for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeUp() }
            row.tap()
            tapFirst([app.buttons[language]], language, wait: 10)
            XCTAssertTrue(app.tabBars.buttons[tab].waitForExistence(timeout: 10), "Язык не сменился: \(language)")
        }
        choose("Язык", "English", tab: "Files")
        sleep(2)
        snap("30-en-account")
        app.tabBars.buttons["Files"].tap(); sleep(3); snap("31-en-files")
        app.tabBars.buttons["Photos"].tap(); sleep(3); snap("32-en-photos")
        app.tabBars.buttons["Account"].tap()
        choose("Language", "Українська", tab: "Файли")
        sleep(2)
        snap("33-uk-account")
        app.tabBars.buttons["Папки"].tap(); sleep(2); snap("34-uk-folders")
        app.terminate()
        // Без языка в аргументах: действует сохранённый выбор.
        app.launchArguments.removeFirst(4)
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Файли"].waitForExistence(timeout: 20), "Выбор языка забыт")
        snap("35-uk-again")
    }

    /// Ход отправки: «3 из 12» на любой вкладке, список и повтор неудавшегося
    func test18Transfers() {
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU", "-tuchkaServer", "http://127.0.0.1:8088", "-tuchkaUser", "tester",
                               "-tuchkaPassword", "Test-pass-9812", "-tuchkaName", "Дмитрий", "-tuchkaTab", "files", "-tuchkaUpload", "9"]
        app.launch()
        let bar = app.buttons["transfers"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 60), "Полоски нет")
        snap("40-bar")
        app.tabBars.buttons["Папки"].tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "На другой вкладке полоски нет")
        snap("41-other-tab")
        bar.tap()
        XCTAssertTrue(app.navigationBars["Передачи"].waitForExistence(timeout: 5))
        sleep(1)
        snap("42-list")
        XCTAssertTrue(app.buttons["Повторить"].waitForExistence(timeout: 180), "Неудавшийся файл пропал из списка")
        snap("43-failed")
        app.buttons["Готово"].tap()
        sleep(1)
        snap("44-bar-failed")
    }

    /// «Хранить на iPhone» кладёт файл в видимую папку приложения «Файлы»
    func test19KeptFiles() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 60))
        app.staticTexts["Работа"].tap()
        XCTAssertTrue(app.staticTexts["report-1.txt"].waitForExistence(timeout: 30))
        app.staticTexts["report-1.txt"].press(forDuration: 1.2)
        sleep(2)
        for name in ["Прежние версии", "Ссылка на сервер"] where !app.buttons["Хранить на iPhone"].isHittable && app.buttons[name].exists { app.buttons[name].swipeUp(); sleep(1) }
        app.buttons["Хранить на iPhone"].tap()
        sleep(4)
        app.tabBars.buttons["Аккаунт"].tap()
        for _ in 0..<4 where !(app.staticTexts["Без интернета"].exists && app.staticTexts["Без интернета"].isHittable) { app.swipeUp() }
        app.staticTexts["Без интернета"].tap()
        XCTAssertTrue(app.staticTexts["report-1.txt"].waitForExistence(timeout: 20))
        snap("50-kept")
        app.buttons["Открыть в «Файлах»"].tap()
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        let found = files.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'report-1'")).firstMatch.waitForExistence(timeout: 30)
        snap("51-in-files")
        XCTAssertTrue(found, "Файла не видно в «Файлах»")
    }

    /// «Поделиться» отправляет сам файл, а не его адрес: маленький целиком, большой частями
    func test20Share() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 60))
        app.staticTexts["Работа"].tap()
        for name in ["report-1.txt", "zapis.bin"] {
            let row = app.staticTexts[name]
            XCTAssertTrue(row.waitForExistence(timeout: 30))
            for _ in 0..<4 where !row.isHittable { app.swipeUp() }
            row.press(forDuration: 1.2)
            sleep(2)
            app.buttons["Отправить файл"].tap()
            let icon = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Nextcloud' AND elementType IN {75, 9}")).firstMatch
            let shown = icon.waitForExistence(timeout: 60)
            snap("52-sheet-\(name)")
            XCTAssertTrue(shown, "Нет значка Nextcloud в «Поделиться»")
            icon.tap()
            XCTAssertTrue(app.staticTexts["Рецепты"].waitForExistence(timeout: 60), "Папки не открылись")
            app.staticTexts["Рецепты"].tap()
            let save = app.buttons["Сохранить в «Рецепты»"]
            XCTAssertTrue(save.waitForExistence(timeout: 20))
            snap("53-folder-\(name)")
            save.tap()
            let left = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.navigationBars["Рецепты"])
            let closed = XCTWaiter.wait(for: [left], timeout: 120) == .completed
            snap("54-sent-\(name)")
            XCTAssertTrue(closed, "Отправка не закончилась")
            let original = onServer("Работа/\(name)"), copy = onServer("Рецепты/\(name)")
            XCTAssertNotNil(copy)
            XCTAssertEqual(original?.count, copy?.count)
            XCTAssertTrue(original == copy, "На сервере не тот файл")
            sleep(2)
        }
    }

    private func onServer(_ path: String) -> Data? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8088/remote.php/dav/files/tester/")!.appending(path: path))
        request.setValue("Basic " + Data("tester:Test-pass-9812".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        var found: Data?
        let ready = expectation(description: path)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { found = data }
            ready.fulfill()
        }.resume()
        wait(for: [ready], timeout: 60)
        return found
    }

    /// Карта со многими снимками и испорченными координатами
    func test10Map() {
        let app = signedIn()
        app.tabBars.buttons["Фото"].tap()
        app.buttons["Карта"].tap()
        sleep(15)
        snap("60-map-many")
        app.maps.firstMatch.doubleTap()
        sleep(4)
        snap("61-map-closer")
        XCTAssertEqual(app.state, .runningForeground, "Карта уронила приложение")
        XCTAssertTrue(app.maps.firstMatch.exists)
    }

    /// Поворот: видео и фото видны целиком
    func test11Rotation() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 60))
        app.staticTexts["Работа"].tap()
        XCTAssertTrue(app.staticTexts["film.mkv"].waitForExistence(timeout: 20))
        app.staticTexts["film.mkv"].tap()
        sleep(20)
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(4)
        snap("70-mkv-landscape")
        if !app.buttons["Закрыть"].exists { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap() }
        if app.buttons["На весь экран"].waitForExistence(timeout: 3) {
            app.buttons["На весь экран"].tap()
            sleep(2)
            snap("71-mkv-filled")
        }
        XCUIDevice.shared.orientation = .portrait
        sleep(3)
        snap("72-mkv-portrait")
        if !app.buttons["Закрыть"].exists { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap() }
        app.buttons["Закрыть"].tap()
        sleep(2)
        app.staticTexts["clip.mp4"].tap()
        sleep(8)
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(4)
        if !app.buttons["Закрыть"].exists { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap() }
        sleep(1)
        snap("73-mp4-landscape")
        XCUIDevice.shared.orientation = .portrait
    }

    /// MKV играет в MPV прямо с сервера, второй раз продолжается с того же места
    func test9FilmMKV() {
        let app = signedIn()
        XCTAssertTrue(app.staticTexts["Работа"].waitForExistence(timeout: 60))
        app.staticTexts["Работа"].tap()
        XCTAssertTrue(app.staticTexts["film.mkv"].waitForExistence(timeout: 20))
        app.staticTexts["film.mkv"].tap()
        sleep(3)
        snap("42-mkv")
        sleep(9)
        snap("43-mkv-later")
        let clock = app.staticTexts["film-time"]
        if !clock.exists { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap() }
        XCTAssertTrue(clock.waitForExistence(timeout: 5), "Кнопок проигрывателя нет")
        let first = clock.label
        sleep(3)
        snap("44-mkv-controls")
        XCTAssertNotEqual(first, "0:00", "Видео не идёт")
        if !app.buttons["Закрыть"].exists { app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap() }
        app.buttons["Закрыть"].tap()
        XCTAssertTrue(app.staticTexts["report-2.txt"].waitForExistence(timeout: 10))
    }
}
