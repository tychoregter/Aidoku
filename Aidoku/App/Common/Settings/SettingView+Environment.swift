//
//  SettingView+Environment.swift
//  Aidoku
//
//  Created by Skitty on 9/20/25.
//

import AidokuRunner
import SwiftUI

struct SettingPageContentKey: EnvironmentKey {
    static var defaultValue: ((String) -> AnyView?)? { nil }
}

struct SettingCustomContentKey: EnvironmentKey {
    static var defaultValue: ((Setting) -> AnyView)? { nil }
}

struct OpenSettingsPageKey: EnvironmentKey {
    static var defaultValue: ((String) -> Void)? { nil }
}

extension EnvironmentValues {
    var settingPageContent: ((String) -> AnyView?)? {
        get { self[SettingPageContentKey.self] }
        set { self[SettingPageContentKey.self] = newValue }
    }

    var settingCustomContent: ((Setting) -> AnyView)? {
        get { self[SettingCustomContentKey.self] }
        set { self[SettingCustomContentKey.self] = newValue }
    }

    var openSettingsPage: ((String) -> Void)? {
        get { self[OpenSettingsPageKey.self] }
        set { self[OpenSettingsPageKey.self] = newValue }
    }
}

extension View {
    func settingPageContent<Content: View>(
        @ContentBuilder _ content: @escaping (String) -> Content?
    ) -> some View {
        environment(\.settingPageContent) { key in
            if let view = content(key) {
                return AnyView(view)
            } else {
                return nil
            }
        }
    }

    func settingCustomContent<Content: View>(
        @ContentBuilder _ content: @escaping (Setting) -> Content
    ) -> some View {
        environment(\.settingCustomContent) { setting in
            AnyView(content(setting))
        }
    }
}
