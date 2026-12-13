// Read the one-time key only from the parent process, never from argv.
import Foundation
import CryptoKit

let key = FileHandle.standardInput.readDataToEndOfFile()
guard CommandLine.arguments.count == 3, key.count == 32 else { exit(2) }
do {
    let input = URL(fileURLWithPath: CommandLine.arguments[1])
    let output = URL(fileURLWithPath: CommandLine.arguments[2])
    let data = try Data(contentsOf: input, options: .mappedIfSafe)
    let box = try AES.GCM.SealedBox(combined: data)
    let archive = try AES.GCM.open(box, using: SymmetricKey(data: key))
    try archive.write(to: output, options: .withoutOverwriting)
} catch {
    exit(1)
}
