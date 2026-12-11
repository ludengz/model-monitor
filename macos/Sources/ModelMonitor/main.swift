import AppKit

let options = Options(CommandLine.arguments)
if let directory = options.iconsetDirectory {
    exit(AppIcon.writeIconset(to: directory) ? 0 : 1)
}
if let directory = options.renderDirectory {
    exit(Preview.render(to: directory, snapshots: options.renderSnapshots) ? 0 : 1)
}

let application = NSApplication.shared
let controller = AppController(options: options)
application.delegate = controller
// A menu bar item only: no Dock icon and no main menu.
application.setActivationPolicy(.accessory)
application.run()
