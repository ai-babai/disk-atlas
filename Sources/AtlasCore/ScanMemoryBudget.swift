import Darwin
import Foundation

private func physicalFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

private func hasCriticalMemoryPressure() -> Bool {
    var level: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 && level >= 4
}

struct ScanMemoryBudget: Sendable {
    // Leave room for macOS and the other running apps even on the smallest supported Mac.
    var limit = min(ProcessInfo.processInfo.physicalMemory / 6, 8 * 1024 * 1024 * 1024)

    func check() throws { if physicalFootprint() >= limit || hasCriticalMemoryPressure() { throw ScanMemoryError() } }
}

struct ScanMemoryError: LocalizedError {
    var errorDescription: String? {
        L10n.text("Анализ остановлен из-за нехватки памяти. Выбери меньше папок и запусти его снова.")
    }
}
