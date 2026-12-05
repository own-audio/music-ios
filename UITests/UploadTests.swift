import XCTest

/// A new own.audio account starts empty: Home says how to add music, and the upload screen
/// opens the Files app for songs and for folders. Needs an own.audio server and an account
/// with no songs: EMPTY_HOST, EMPTY_USER and EMPTY_PASSWORD (a fresh local stack with open
/// registration will do). What happens after the pick is the upload itself, tested against
/// real servers with `-debugUploadPaths`.
final class UploadTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testEmptyLibraryLeadsToTheFilesApp() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["EMPTY_HOST"], let user = env["EMPTY_USER"], let password = env["EMPTY_PASSWORD"] else {
            throw XCTSkip("EMPTY_HOST is not set")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-uiTestReset", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-debugServerHost", host, "-debugServerUser", user, "-debugServerPassword", password]
        app.launchChecked()

        let upload = app.buttons["addMusic.upload"]
        XCTAssertTrue(upload.waitForExistence(timeout: 30), "an empty library shows the Add Your Music card")
        XCTAssertTrue(app.buttons["home.shuffleAll"].waitForNonExistence(timeout: 10), "nothing to shuffle in an empty library")
        XCTAssertTrue(app.descendants(matching: .any)["addMusic.open"].exists, "the web app is offered too")
        XCTAssertTrue(upload.isEnabled)
        attach(app, "1-empty-home")

        upload.tap()
        let songs = app.buttons["upload.songs"]
        XCTAssertTrue(songs.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["upload.folders"].exists)
        attach(app, "2-upload-music")

        for (button, name) in [(songs, "3-files-songs"), (app.buttons["upload.folders"], "4-files-folders")] {
            button.tap()
            // The Files picker runs out of process but shows in the app's tree.
            let cancel = app.buttons["Cancel"]
            XCTAssertTrue(cancel.waitForExistence(timeout: 15), "the Files picker opens")
            attach(app, name)
            cancel.tap()
            XCTAssertTrue(songs.waitForExistence(timeout: 10))
        }
    }

    /// Once the library has songs the card is gone, but uploading stays in sight: next to
    /// Shuffle All on Home and at the top of the Library tab. FILLED_HOST, FILLED_USER and
    /// FILLED_PASSWORD: an own.audio account with at least one song.
    func testUploadStaysInSightWithSongs() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["FILLED_HOST"], let user = env["FILLED_USER"], let password = env["FILLED_PASSWORD"] else {
            throw XCTSkip("FILLED_HOST is not set")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-uiTestReset", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-debugServerHost", host, "-debugServerUser", user, "-debugServerPassword", password]
        app.launchChecked()

        let upload = app.buttons["home.upload"]
        XCTAssertTrue(upload.waitForExistence(timeout: 30), "Upload is next to Shuffle All")
        XCTAssertTrue(app.buttons["home.shuffleAll"].exists)
        XCTAssertFalse(app.buttons["addMusic.upload"].exists, "the empty-library card is gone")
        attach(app, "5-home-with-songs")
        upload.tap()
        XCTAssertTrue(app.buttons["upload.songs"].waitForExistence(timeout: 10))
        app.buttons["upload.done.button"].tap()

        // The iPad's tabs sit at the top and are not a tab bar to XCUITest.
        let tabBarLibrary = app.tabBars.buttons["Library"]
        (tabBarLibrary.exists ? tabBarLibrary : app.buttons["Library"].firstMatch).tap()
        let library = app.buttons["library.upload"]
        XCTAssertTrue(library.waitForExistence(timeout: 10), "the Library tab has the upload button")
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(app.buttons["library.uploadRow"].exists, "and a row under the sections")
        } else {
            XCTAssertTrue(app.descendants(matching: .any)["library.artists"].exists, "on iPad it is in the sidebar")
        }
        attach(app, "6-library")
        library.tap()
        XCTAssertTrue(app.buttons["upload.songs"].waitForExistence(timeout: 10))
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
