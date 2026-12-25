import Cocoa
import Carbon
import IOKit
import IOKit.hid
import IOKit.hidsystem

/// 대문자 고정 상태를 직접 켜고 끈다
enum CapsLock {
    static func set(_ on: Bool) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS else { return }
        defer { IOServiceClose(connect) }
        IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), on)
    }

    static var isOn: Bool {
        CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
    }
}

/// Caps Lock 키의 누름·뗌을 키보드 장치에서 직접 듣는다 (입력기에는 뗌 신호가 오지 않아서).
/// 짧게(0.4초 미만) = 한/영 + 대문자 고정 되돌림, 길게 = 대문자 고정 유지. '입력 모니터링' 권한 필요.
final class CapsMonitor {
    static let shared = CapsMonitor()

    /// 짧게 눌렀을 때 (OG키보드가 지금 입력 소스일 때만 불림)
    var onTap: (() -> Void)?
    private var manager: IOHIDManager?
    private var downAt: Date?
    /// 한글 상태에서 대문자 고정을 켰으면, 풀 때 한글로 돌아간다
    private var restoreHangul = false
    private let longPress: TimeInterval = 0.4

    func start() {
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            keyLog.info("입력 모니터링 권한 요청")
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [
            kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
            kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard,
        ] as CFDictionary)
        IOHIDManagerSetInputValueMatching(m, [
            kIOHIDElementUsagePageKey: kHIDPage_KeyboardOrKeypad,
            kIOHIDElementUsageKey: kHIDUsage_KeyboardCapsLock,
        ] as CFDictionary)
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, value in
            guard let ctx = ctx else { return }
            let monitor = Unmanaged<CapsMonitor>.fromOpaque(ctx).takeUnretainedValue()
            let pressed = IOHIDValueGetIntegerValue(value) != 0
            DispatchQueue.main.async { monitor.handle(pressed: pressed) }
        }, me)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        keyLog.info("Caps Lock 감시 시작: \(r == kIOReturnSuccess ? "성공" : "오류 \(r)", privacy: .public)")
        manager = m
    }

    /// B18: Caps Lock을 떼기 전에 다른 키가 눌림 (빠르게 치면 'Caps Lock 누름 → k 누름 → Caps Lock 뗌' 순서가 된다).
    /// 뗄 때까지 기다리면 그 키가 영문 대문자로 나가므로(av-pipeline과 → av-pipelineK…), 0.4초 안이면 지금 짧게 누른 것으로 처리한다.
    /// 입력기가 그 키를 처리하기 전에 부른다. 처리했으면 true.
    @discardableResult
    func tapEarlyIfHeld() -> Bool {
        guard let start = downAt, Date().timeIntervalSince(start) < longPress,
              InputSources.ogIsCurrent else { return false }
        downAt = nil   // 뗄 때는 아무것도 하지 않게
        if CapsLock.isOn { CapsLock.set(false) }
        keyLog.info("Caps Lock 떼기 전에 다음 키 → 짧게 누른 것으로 보고 한/영")
        onTap?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { StatusBar.shared.update() }
        return true
    }

    private func handle(pressed: Bool) {
        if pressed {
            if downAt == nil { downAt = Date() }   // 장치가 여럿이면 같은 누름이 두 번 올 수 있음
            return
        }
        guard let start = downAt else { return }
        downAt = nil
        let held = Date().timeIntervalSince(start)
        guard InputSources.ogIsCurrent else { return }
        // 뗄 때쯤엔 맥이 이미 대문자 고정을 바꿔 둔 상태
        let on = CapsLock.isOn
        keyLog.info("Caps Lock \(held, format: .fixed(precision: 2), privacy: .public)초, 대문자 고정 \(on ? "켜짐" : "꺼짐", privacy: .public)")
        if held < longPress && on {
            CapsLock.set(false)        // 짧게: 방금 켜진 대문자 고정을 되돌리고 한/영
            onTap?()
        } else if on {
            // 길게: 대문자 고정 = 영문 대문자. 한글이었으면 영문으로 바꾸고, 풀 때 한글로 되돌린다
            if ModeState.hangul {
                InputController.active?.commit(nil)
                restoreHangul = true
                ModeState.hangul = false
            }
            ModeIndicator.shared.showCaps()
        } else {
            // 대문자 고정 해제: 길게 누르기 전 상태로
            if restoreHangul {
                restoreHangul = false
                ModeState.hangul = true
            }
            ModeIndicator.shared.show(hangul: ModeState.hangul)
        }
        // 대문자 고정 상태가 반영된 뒤 메뉴바 아이콘 갱신
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { StatusBar.shared.update() }
    }

}
