import Foundation
import ObjectiveC

/// 内置插件自注册基类：任何模块只需定义一个 `@objc(MokukuXxxPluginModule)` 子类，
/// 宿主启动时即通过 ObjC 运行时自动发现、按 `sortOrder` 排序挂载，彻底告别修改 `MokukuApp.swift` 硬编码列表。
@MainActor
class MokukuPluginModule: NSObject {
    class var sortOrder: Int { 100 }

    class func makeRegistration() -> ExtensionRegistration {
        fatalError("Subclasses of MokukuPluginModule must override makeRegistration()")
    }

    class func runSelfCheck() async throws -> Bool {
        true
    }
}

@MainActor
enum PluginRegistry {
    static func discoverBuiltInModules() -> [MokukuPluginModule.Type] {
        var count = objc_getClassList(nil, 0)
        guard count > 0 else { return [] }
        let classes = UnsafeMutablePointer<AnyClass>.allocate(capacity: Int(count))
        defer { classes.deallocate() }
        let autoreleasing = AutoreleasingUnsafeMutablePointer<AnyClass>(classes)
        count = objc_getClassList(autoreleasing, count)

        let baseClass: AnyClass = MokukuPluginModule.self
        var found: [MokukuPluginModule.Type] = []
        for i in 0..<Int(count) {
            let candidate: AnyClass = classes[i]
            if candidate == baseClass { continue }
            var cursor: AnyClass? = class_getSuperclass(candidate)
            var isSubclass = false
            while let current = cursor {
                if current == baseClass {
                    isSubclass = true
                    break
                }
                cursor = class_getSuperclass(current)
            }
            if isSubclass, let moduleType = candidate as? MokukuPluginModule.Type {
                found.append(moduleType)
            }
        }
        return found.sorted { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder {
                return lhs.sortOrder < rhs.sortOrder
            }
            return String(describing: lhs) < String(describing: rhs)
        }
    }

    static func discoverBuiltInRegistrations() -> [ExtensionRegistration] {
        var seen = Set<String>()
        var result: [ExtensionRegistration] = []
        for module in discoverBuiltInModules() {
            let reg = module.makeRegistration()
            if seen.insert(reg.id).inserted {
                result.append(reg)
            }
        }
        return result
    }

    static func discoverAllRegistrations(externalDir: URL? = nil) -> [ExtensionRegistration] {
        var result = discoverBuiltInRegistrations()
        var seen = Set(result.map(\.id))
        let external = ExternalPluginLoader.discover(in: externalDir)
        for reg in external {
            if seen.insert(reg.id).inserted {
                result.append(reg)
            }
        }
        return result
    }

    static func runAllPluginSelfChecks() async throws -> [String] {
        var passed: [String] = []
        for module in discoverBuiltInModules() {
            let ok = try await module.runSelfCheck()
            if !ok {
                throw NSError(
                    domain: "PluginRegistry",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Plugin self-check failed: \(module)"]
                )
            }
            passed.append(String(describing: module))
        }
        return passed
    }
}
