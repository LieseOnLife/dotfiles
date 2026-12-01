// SteerMouse settings <-> plist, for keeping SteerMouse in this public repo.
//
// SteerMouse keeps everything in one binary Core Data store, Device.smsetting, together
// with the license (the UserInfo entity). This tool opens the store with SteerMouse's own
// data model and moves only the mouse settings (devices, app profiles, button actions,
// cursor speeds) in and out of a readable XML plist. The license never leaves the machine.
//
//   swift smsettings.swift export [settings.plist]   live store -> plist
//   swift smsettings.swift import [settings.plist]   plist -> live store (quits and relaunches
//                                                     SteerMouse Manager, backs up the store)
//
// STEERMOUSE_STORE points the tool at another store file (testing); then Manager is left alone.

import AppKit
import CoreData

let managerBundleID = "jp.plentycom.boa.SteerMouse"
let managerApp = URL(fileURLWithPath: "/Applications/SteerMouse.app/Contents/Library/LoginItems/SteerMouse Manager.app")
let modelURL = managerApp.appendingPathComponent("Contents/Resources/Device.momd")
let liveStore = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/SteerMouse & CursorSense/Device.smsetting")
let defaultPlist = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    .appendingPathComponent("settings.plist")

// Entities exported, as children of Device. UserInfo (the license) is deliberately absent.
let rootEntity = "Device"
let keptEntity = "UserInfo"
let formatKey = "modelVersion"
let devicesKey = "devices"

struct Failure: Error, CustomStringConvertible { let description: String }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("smsettings: \(message)\n".utf8))
    exit(1)
}

func loadModel() throws -> (NSManagedObjectModel, String) {
    guard let loaded = NSManagedObjectModel(contentsOf: modelURL) else {
        throw Failure(description: "cannot load SteerMouse data model at \(modelURL.path); is SteerMouse installed?")
    }
    // SteerMouse's own classes (PS80x...) are not available here; plain objects are enough.
    // Models loaded from disk are immutable; a copy is not.
    let model = loaded.copy() as! NSManagedObjectModel
    for entity in model.entities { entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self) }
    let info = NSDictionary(contentsOf: modelURL.appendingPathComponent("VersionInfo.plist"))
    guard let version = info?["NSManagedObjectModel_CurrentVersionName"] as? String else {
        throw Failure(description: "cannot read the data model version")
    }
    return (model, version)
}

func openContext(_ model: NSManagedObjectModel, store: URL) throws -> NSManagedObjectContext {
    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
    try coordinator.addPersistentStore(ofType: NSBinaryStoreType, configurationName: nil, at: store, options: nil)
    let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    return context
}

// MARK: export

func plistValue(_ value: Any, _ attribute: NSAttributeDescription) -> Any {
    switch attribute.attributeType {
    case .booleanAttributeType: return NSNumber(value: (value as! NSNumber).boolValue)
    case .integer16AttributeType, .integer32AttributeType, .integer64AttributeType:
        return NSNumber(value: (value as! NSNumber).int64Value)
    default: return value
    }
}

func sortKey(_ dict: [String: Any]) -> String {
    // Stable order so the plist diffs cleanly: devices by USB id, apps by index then id,
    // actions by button then scroll name, cursor speeds by slot.
    let parts: [Any?] = [dict["vid"], dict["pid"], dict["transport"], dict["index"], dict["bundleID"],
                         dict["button"], dict["modkeys"], dict["name"], dict["scroll"]]
    return parts.map { part in
        if let n = part as? NSNumber { return String(format: "%020lld", n.int64Value) }
        return part.map { "\($0)" } ?? ""
    }.joined(separator: "|")
}

func exportObject(_ object: NSManagedObject) -> [String: Any] {
    var dict: [String: Any] = [:]
    for (name, attribute) in object.entity.attributesByName {
        if let value = object.value(forKey: name) { dict[name] = plistValue(value, attribute) }
    }
    for (name, relationship) in object.entity.relationshipsByName where relationship.isToMany {
        let children = (object.value(forKey: name) as! Set<NSManagedObject>).map(exportObject)
        if !children.isEmpty { dict[name] = children.sorted { sortKey($0) < sortKey($1) } }
    }
    return dict
}

func export(to plist: URL, store: URL) throws {
    guard FileManager.default.fileExists(atPath: store.path) else {
        throw Failure(description: "no SteerMouse settings at \(store.path)")
    }
    let (model, version) = try loadModel()
    let context = try openContext(model, store: store)
    let devices = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: rootEntity)).map(exportObject)
    let root: [String: Any] = [formatKey: version, devicesKey: devices.sorted { sortKey($0) < sortKey($1) }]
    let data = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    try data.write(to: plist, options: .atomic)
    print("Exported \(devices.count) device(s) to \(plist.path)")
}

// MARK: import

func storeValue(_ value: Any, _ attribute: NSAttributeDescription) -> Any {
    switch attribute.attributeType {
    case .booleanAttributeType: return NSNumber(value: (value as! NSNumber).boolValue)
    default: return value
    }
}

func insert(_ dict: [String: Any], entity: NSEntityDescription, into context: NSManagedObjectContext) throws -> NSManagedObject {
    let object = NSManagedObject(entity: entity, insertInto: context)
    // The model gives some attributes defaults (modkeys = 0); an export leaves out what the
    // store had unset, so clear them to get back exactly what was exported.
    for name in entity.attributesByName.keys where dict[name] == nil { object.setValue(nil, forKey: name) }
    for (key, value) in dict {
        if let attribute = entity.attributesByName[key] {
            object.setValue(storeValue(value, attribute), forKey: key)
        } else if let relationship = entity.relationshipsByName[key], relationship.isToMany,
                  let children = value as? [[String: Any]] {
            let set = object.mutableSetValue(forKey: key)
            for child in children { set.add(try insert(child, entity: relationship.destinationEntity!, into: context)) }
        } else {
            throw Failure(description: "\(entity.name!) has no attribute or list named '\(key)'")
        }
    }
    return object
}

func runningManagers() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: managerBundleID)
}

func quitManager() throws -> Bool {
    let running = runningManagers()
    for app in running { app.terminate() }
    let deadline = Date().addingTimeInterval(10)
    while !runningManagers().isEmpty {
        if Date() > deadline { throw Failure(description: "SteerMouse Manager did not quit within 10s") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }
    return !running.isEmpty
}

func launchManager() {
    let done = DispatchSemaphore(value: 0)
    NSWorkspace.shared.openApplication(at: managerApp, configuration: NSWorkspace.OpenConfiguration()) { _, error in
        if let error { FileHandle.standardError.write(Data("smsettings: relaunch failed: \(error)\n".utf8)) }
        done.signal()
    }
    while done.wait(timeout: .now()) == .timedOut { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
}

func importSettings(from plist: URL, store: URL, manageApp: Bool) throws {
    let data = try Data(contentsOf: plist)
    guard let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let devices = root[devicesKey] as? [[String: Any]] else {
        throw Failure(description: "\(plist.path) is not a smsettings export")
    }
    let (model, version) = try loadModel()
    guard root[formatKey] as? String == version else {
        throw Failure(description: "\(plist.path) was exported from data model \(root[formatKey] ?? "?"), SteerMouse now uses \(version); export again from a machine on this version")
    }

    let relaunch = manageApp ? try quitManager() : false
    defer { if relaunch { launchManager() } }

    if FileManager.default.fileExists(atPath: store.path) {
        let backup = store.appendingPathExtension("backup")
        try? FileManager.default.removeItem(at: backup)
        try FileManager.default.copyItem(at: store, to: backup)
        print("Backed up current settings to \(backup.path)")
    }

    let context = try openContext(model, store: store)
    // Replace everything but the license.
    for entity in model.entities where entity.name != keptEntity {
        for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity.name!)) { context.delete(object) }
    }
    let deviceEntity = model.entitiesByName[rootEntity]!
    for device in devices { _ = try insert(device, entity: deviceEntity, into: context) }
    try context.save()
    print("Imported \(devices.count) device(s) from \(plist.path)")
}

// MARK: main

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first, ["export", "import"].contains(command), args.count <= 2 else {
    fail("usage: smsettings.swift export|import [settings.plist]")
}
let plist = args.count == 2 ? URL(fileURLWithPath: args[1]) : defaultPlist
let override = ProcessInfo.processInfo.environment["STEERMOUSE_STORE"]
let store = override.map { URL(fileURLWithPath: $0) } ?? liveStore

do {
    if command == "export" { try export(to: plist, store: store) }
    else { try importSettings(from: plist, store: store, manageApp: override == nil) }
} catch {
    fail("\(error)")
}
