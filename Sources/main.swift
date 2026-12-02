import AppKit
import Foundation

if CommandLine.arguments.count > 1 {
    let args = Array(CommandLine.arguments.dropFirst())
    let ddc = DDCDisplay()
    switch args[0] {
    case "get":
        guard let reading = ddc.readSync() else {
            fputs("Could not read the monitor. Turn on DDC/CI in the BenQ menu (System → DDC/CI).\n", stderr)
            exit(1)
        }
        print("\(reading.name) \(reading.percent)% (\(reading.current)/\(reading.max))")
    case "set":
        guard args.count == 2, let percent = Int(args[1]), (0...100).contains(percent) else {
            fputs("Usage: BenQBrightness set <0-100>\n", stderr)
            exit(2)
        }
        guard ddc.writeSync(percent: percent) else {
            fputs("Could not set brightness.\n", stderr)
            exit(1)
        }
        usleep(80_000)
        if let reading = ddc.readSync() {
            print("\(reading.name) \(reading.percent)%")
        } else {
            print("Set to \(percent)%")
        }
    default:
        fputs("Usage: BenQBrightness get | set <0-100>\n", stderr)
        exit(2)
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
AppDelegate.shared = delegate
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
