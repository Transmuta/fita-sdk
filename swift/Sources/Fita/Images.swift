import FitaCrash
import Foundation

// The images loaded in the process, which take the stack's addresses to the dSYM of each one.
extension ErrorReport {
    /// An image loaded in the process (the app, a framework).
    struct Image: Equatable, Sendable {
        let name: String
        let address: UInt64
        let size: UInt64
        let vmaddr: UInt64
        let uuid: String?

        var shortName: String {
            name.split(separator: "/").last.map(String.init) ?? name
        }

        func contains(_ pointer: UInt) -> Bool {
            let p = UInt64(pointer)
            // without adding: a corrupted address in the crash file would overflow the integer
            return p >= address && p - address < size
        }

        /// In Sentry's `debug_meta.images`, which the translation by the dSYM uses.
        var json: JSON {
            var out: [(String, JSON)] = [
                ("type", .string("macho")),
                ("code_file", .string(name)),
                ("image_addr", .string(ErrorReport.hex(UInt(address)))),
                ("image_size", .int(Int64(clamping: size))),
                ("image_vmaddr", .string(ErrorReport.hex(UInt(vmaddr)))),
            ]
            if let uuid { out.append(("debug_id", .string(uuid))) }
            return .object(out)
        }

        init(name: String, address: UInt64, size: UInt64, vmaddr: UInt64, uuid: String?) {
            self.name = name
            self.address = address
            self.size = size
            self.vmaddr = vmaddr
            self.uuid = uuid
        }

        init?(json: JSON) {
            guard let name = json["code_file"]?.string,
                let address = json["image_addr"]?.string.flatMap(Image.parseHex),
                let size = json["image_size"]?.number.flatMap(UInt64.init(exactly:))
            else { return nil }
            self.init(
                name: name, address: address, size: size,
                vmaddr: json["image_vmaddr"]?.string.flatMap(Image.parseHex) ?? 0,
                uuid: json["debug_id"]?.string
            )
        }

        static func parseHex(_ text: String) -> UInt64? {
            UInt64(text.hasPrefix("0x") ? String(text.dropFirst(2)) : text, radix: 16)
        }
    }

    /// The images loaded now: the app first (only on Apple; outside it, none).
    static func loadedImages() -> [Image] {
        var images: [Image] = []
        for index in 0..<fita_image_count() {
            var raw = fita_image()
            if fita_image_at(index, &raw) == 0, let name = raw.name {
                let uuid = raw.has_uuid != 0 ? UUID(uuid: raw.uuid).uuidString : nil
                images.append(Image(name: String(cString: name), address: raw.address, size: raw.size, vmaddr: raw.vmaddr, uuid: uuid))
            }
        }
        return images
    }
}
