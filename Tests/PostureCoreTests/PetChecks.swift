import Foundation
import CoreGraphics
import PostureCore

struct PetChecks {
    func placement() {
        for petSize in [CGSize(width:104,height:174),PetPlacement.companionSize] {
        for area in [CGRect(x:0,y:0,width:1440,height:850), CGRect(x:-1920,y:50,width:1920,height:1030)] {
            for anchor in [CGPoint(x:area.minX,y:area.minY),CGPoint(x:area.maxX-petSize.width,y:area.maxY-petSize.height),CGPoint(x:area.midX,y:area.midY)] {
                let cat = CGRect(origin:anchor,size:petSize)
                let sizes = Array(repeating:CGSize(width:110,height:76),count:4)
                for seed in 0..<24 {
                    let frames = PetPlacement.bubbles(around:cat,sizes:sizes,in:area,seed:seed)
                    expectTrue(frames == PetPlacement.bubbles(around:cat,sizes:sizes,in:area,seed:seed))
                    expectTrue(frames.count == 4)
                    for frame in frames {
                        expectTrue(area.contains(frame))
                        expectTrue(frame.intersection(cat).isNull || frame.intersection(cat).width*frame.intersection(cat).height < 1)
                    }
                    for i in frames.indices { for j in frames.indices where i < j {
                        expectTrue(!frames[i].intersects(frames[j]))
                    } }
                }
            }
        }
        }
        let box = CGRect(x:0,y:0,width:1200,height:800)
        let cat = CGRect(x:400,y:300,width:104,height:174)
        let sizes = Array(repeating:CGSize(width:110,height:76),count:3)
        let first = PetPlacement.bubbles(around:cat,sizes:sizes,in:box,seed:4)
        let next = PetPlacement.bubbles(around:cat,sizes:Array(sizes.dropFirst()),in:box,seed:4,preferred:Array(first.dropFirst()).map { Optional($0) })
        expectTrue(next == Array(first.dropFirst()))
        let small = CGRect(origin:CGPoint(x:500,y:250),size:PetPlacement.companionSize)
        for seed in 0..<24 {
            let first = PetPlacement.bubbles(around:small,sizes:[CGSize(width:110,height:76)],in:box,seed:seed)[0]
            expectTrue(first.minY >= small.maxY)
            expectTrue(abs(first.midX-small.midX) < 40)
        }
        // Two simultaneous messages stay around the head rather than stacking far above it.
        for x in [box.minX+8,box.midX,box.maxX-PetPlacement.companionSize.width-8] {
            let pet = CGRect(origin:CGPoint(x:x,y:250),size:PetPlacement.companionSize)
            for seed in 0..<24 {
                let frames = PetPlacement.bubbles(around:pet,sizes:Array(repeating:CGSize(width:110,height:76),count:2),in:box,seed:seed)
                let head = PetPlacement.headCenter(in:pet)
                for frame in frames { expectTrue(hypot(frame.midX-head.x,frame.midY-head.y) < 145) }
                expectFalse(frames[0].intersects(frames[1]))
            }
        }
        let bounds = CGRect(x:0,y:0,width:110,height:76)
        let body = bounds.insetBy(dx:12,dy:12)
        for step in 0..<72 {
            let angle = Double(step)*Double.pi/36
            let target = CGPoint(x:bounds.midX+500*cos(angle),y:bounds.midY+500*sin(angle))
            let tip = PetPlacement.tailTip(body:body,bounds:bounds,target:target)
            let dx = tip.x-body.midX, dy = tip.y-body.midY
            expectTrue(bounds.contains(tip))
            expectTrue(abs(dx*sin(angle)-dy*cos(angle)) < 0.001)
            expectTrue(dx*cos(angle)+dy*sin(angle) > 0)
        }
        expectTrue(abs(PetPlacement.companionSize.width/104-0.6)<0.0001 && abs(PetPlacement.companionSize.height/174-0.6)<0.0001)
        let area = CGRect(x:0,y:0,width:800,height:600)
        expectTrue(area.contains(PetPlacement.clamp(CGRect(x:-200,y:800,width:104,height:174),to:area)))
    }

    func displayTopologyMemory() {
        let builtIn = ConnectedDisplayDescriptor(id: "builtin-1", name: "Built-in Retina Display", isBuiltIn: true)
        let extHome = ConnectedDisplayDescriptor(id: "ext-home", name: "P275MV MAX", isBuiltIn: false)
        let extHomeRedocked = ConnectedDisplayDescriptor(id: "ext-home-dock2", name: "P275MV MAX", isBuiltIn: false)
        let extOffice = ConnectedDisplayDescriptor(id: "ext-office", name: "Dell U2723QE", isBuiltIn: false)

        let dualHome = [builtIn, extHome]
        let single = [builtIn]
        let dualHomeRedocked = [builtIn, extHomeRedocked]
        let dualOffice = [builtIn, extOffice]

        // 场景 1：双屏保存在外接屏 -> 断开并在内置屏调整贴边 -> 接回外接屏必须恢复外接屏，再断开仍记住内置屏
        var store = PetDisplayPlacementStore()
        store.save(StoredPetPlacement(screenID: extHome.id, screenName: extHome.name, x: 0.90, y: 0.98, edge: nil, updatedAt: 10),
                   isBuiltIn: false, connected: dualHome)
        store.save(StoredPetPlacement(screenID: builtIn.id, screenName: builtIn.name, x: 0.20, y: 0.30, edge: "left", updatedAt: 20),
                   isBuiltIn: true, connected: single)
        let backToDual = store.resolve(connected: dualHome, preferredFallbackID: extHome.id, legacyScreenID: builtIn.id, legacyX: 0.20, legacyY: 0.30, legacyEdge: "left")
        expectEqual(backToDual?.display.id, extHome.id)
        expectEqual(backToDual?.x ?? -1, 0.90, accuracy: 0.001)
        expectEqual(backToDual?.y ?? -1, 0.98, accuracy: 0.001)
        expectNil(backToDual?.edge)
        let backToSingle = store.resolve(connected: single, preferredFallbackID: builtIn.id, legacyScreenID: extHome.id, legacyX: 0.90, legacyY: 0.98, legacyEdge: nil)
        expectEqual(backToSingle?.display.id, builtIn.id)
        expectEqual(backToSingle?.x ?? -1, 0.20, accuracy: 0.001)
        expectEqual(backToSingle?.edge, "left")

        // 场景 2：双屏模式下用户主动把小灰猫拖回内置屏，断开再重连应尊重用户在双屏下选内置屏的决定
        var dualBuiltInStore = PetDisplayPlacementStore()
        dualBuiltInStore.save(StoredPetPlacement(screenID: extHome.id, screenName: extHome.name, x: 0.85, y: 0.80, edge: nil, updatedAt: 10),
                              isBuiltIn: false, connected: dualHome)
        dualBuiltInStore.save(StoredPetPlacement(screenID: builtIn.id, screenName: builtIn.name, x: 0.15, y: 0.50, edge: nil, updatedAt: 30),
                              isBuiltIn: true, connected: dualHome)
        dualBuiltInStore.save(StoredPetPlacement(screenID: builtIn.id, screenName: builtIn.name, x: 0.60, y: 0.40, edge: "right", updatedAt: 40),
                              isBuiltIn: true, connected: single)
        let reconnectedChoice = dualBuiltInStore.resolve(connected: dualHome, preferredFallbackID: extHome.id, legacyScreenID: builtIn.id, legacyX: 0.60, legacyY: 0.40, legacyEdge: "right")
        expectEqual(reconnectedChoice?.display.id, builtIn.id)
        expectEqual(reconnectedChoice?.x ?? -1, 0.15, accuracy: 0.001)
        expectNil(reconnectedChoice?.edge)

        // 场景 3：换扩展坞导致外接屏硬件哈希改变，但屏幕名仍为 "P275MV MAX"，按名称回退恢复
        let redocked = store.resolve(connected: dualHomeRedocked, preferredFallbackID: builtIn.id, legacyScreenID: builtIn.id, legacyX: 0.20, legacyY: 0.30, legacyEdge: "left")
        expectEqual(redocked?.display.id, extHomeRedocked.id)
        expectEqual(redocked?.x ?? -1, 0.90, accuracy: 0.001)
        expectEqual(redocked?.y ?? -1, 0.98, accuracy: 0.001)

        // 场景 4：从旧版单槽位升级后先在离座单屏启动并拖动了内置屏，接回外接屏后仍能找回旧外接屏位置
        var legacyStore = PetDisplayPlacementStore()
        expectTrue(legacyStore.seedLegacyIfNeeded(screenID: extHome.id, x: 0.91, y: 0.66, edge: nil, connected: single, now: 1))
        legacyStore.save(StoredPetPlacement(screenID: builtIn.id, screenName: builtIn.name, x: 0.12, y: 0.24, edge: nil, updatedAt: 2),
                         isBuiltIn: true, connected: single)
        let upgradedReturn = legacyStore.resolve(connected: dualHome, preferredFallbackID: builtIn.id, legacyScreenID: builtIn.id, legacyX: 0.12, legacyY: 0.24, legacyEdge: nil)
        expectEqual(upgradedReturn?.display.id, extHome.id)
        expectEqual(upgradedReturn?.x ?? -1, 0.91, accuracy: 0.001)
        expectEqual(upgradedReturn?.y ?? -1, 0.66, accuracy: 0.001)

        // 场景 5：不同外接屏各自独立记忆
        store.save(StoredPetPlacement(screenID: extOffice.id, screenName: extOffice.name, x: 0.08, y: 0.72, edge: "left", updatedAt: 50),
                   isBuiltIn: false, connected: dualOffice)
        let homeRes = store.resolve(connected: dualHome, preferredFallbackID: builtIn.id, legacyScreenID: nil, legacyX: nil, legacyY: nil, legacyEdge: nil)
        let officeRes = store.resolve(connected: dualOffice, preferredFallbackID: builtIn.id, legacyScreenID: nil, legacyX: nil, legacyY: nil, legacyEdge: nil)
        expectEqual(homeRes?.display.id, extHome.id)
        expectEqual(homeRes?.x ?? -1, 0.90, accuracy: 0.001)
        expectNil(homeRes?.edge)
        expectEqual(officeRes?.display.id, extOffice.id)
        expectEqual(officeRes?.x ?? -1, 0.08, accuracy: 0.001)
        expectEqual(officeRes?.edge, "left")
    }
}
