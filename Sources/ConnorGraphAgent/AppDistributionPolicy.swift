import Foundation

public enum AppDistributionPolicy {
    public static var isAppStoreBuild: Bool {
        Bundle.main.object(forInfoDictionaryKey: "ConnorDistributionChannel") as? String == "app-store"
    }

    public static let externalProcessUnavailableMessage = "App Store 版本不支持启动外部命令行程序。请使用内置文件工具或原生附件解析。"
}
