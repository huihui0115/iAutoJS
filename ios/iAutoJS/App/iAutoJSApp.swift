//
//  iAutoJSApp.swift
//  iAutoJS 应用入口
//

import SwiftUI

@main
struct iAutoJSApp: App {
    @StateObject private var controller = AppController()

    var body: some Scene {
        WindowGroup {
            ContentView(
                controller: controller,
                jsRuntime: controller.jsRuntime,
                localServer: controller.localServer
            )
            .onOpenURL { url in
                controller.handleIncomingURL(url)
            }
        }
    }
}
