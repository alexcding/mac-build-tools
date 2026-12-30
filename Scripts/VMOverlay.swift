// Only used while preparing an optional simulator template. The input is a
// private, read-only mount. DiskImageKit creates the first writable layer.
import Foundation
import DiskImageKit

guard CommandLine.arguments.count == 3, #available(macOS 27, *) else { exit(2) }
let base = URL(fileURLWithPath: CommandLine.arguments[1])
let layer = URL(fileURLWithPath: CommandLine.arguments[2])
let source = try DiskImage(opening: .open(url: base, mode: .readOnly))
guard source.format == .asif, source.layerType == nil, source.layerUUID != nil,
      !FileManager.default.fileExists(atPath: layer.path) else { exit(1) }
let stack = try source.appending(.asifLayer(url: layer, type: .overlay))
print(stack.blockSize.rawValue, stack.blockCount)
