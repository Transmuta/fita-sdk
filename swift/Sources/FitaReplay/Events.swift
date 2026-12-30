import Fita

/// An event of a recording (`events` in `contract/device_replay.json`), which Fita only takes to the letter: a page with a
/// single image, that image being replaced, and what happened. Nothing else can be said here.
struct Event: Sendable {
    /// In ms since 1970.
    var at: Int64
    private let type: Int64
    private let data: JSON

    private static let imageId: JSON = 6

    var json: JSON { ["type": .int(type), "timestamp": .int(at), "data": data] }

    static func size(_ at: Int64, _ width: Int, _ height: Int) -> Event {
        Event(at: at, type: 4, data: ["href": "about:blank", "width": .int(Int64(width)), "height": .int(Int64(height))])
    }

    static func snapshot(_ at: Int64, _ picture: String) -> Event {
        let image = element(
            imageId, "img", ["src": .string(picture), "style": "display:block;width:100vw;height:100vh;object-fit:contain"])
        let body = element(5, "body", ["style": "margin:0;overflow:hidden;background:#000"], [image])
        let html = element(3, "html", [:], [element(4, "head", [:]), body])
        let type: JSON = ["type": 1, "id": 2, "name": "html", "publicId": "", "systemId": ""]
        let page: JSON = ["type": 0, "id": 1, "childNodes": [type, html]]
        return Event(at: at, type: 2, data: ["node": page, "initialOffset": ["left": 0, "top": 0]])
    }

    static func frame(_ at: Int64, _ picture: String) -> Event {
        let change: JSON = ["id": imageId, "attributes": ["src": .string(picture)]]
        return Event(at: at, type: 3, data: ["source": 0, "texts": [], "attributes": [change], "removes": [], "adds": []])
    }

    static func screen(_ at: Int64, _ path: String) -> Event {
        fact(at, [("kind", "nav"), ("path", .string(path))])
    }

    /// `times`: how many in the same place, from the third on.
    static func touch(_ at: Int64, _ place: Place, times: Int) -> Event {
        let isRage = times >= 3
        let sides = [("x", place.x), ("y", place.y), ("pw", place.width), ("ph", place.height), ("vw", place.width), ("vh", place.height)]
        return fact(
            at,
            [("kind", isRage ? "rage" : "click")] + sides.map { ($0, .int(Int64($1))) }
                + (isRage ? [("n", .int(Int64(times)))] : []))
    }

    static func error(_ at: Int64, _ message: String, where place: String) -> Event {
        fact(at, [("kind", "error"), ("message", .string(message)), ("where", .string(place))])
    }

    private static func fact(_ at: Int64, _ payload: [(String, JSON)]) -> Event {
        Event(at: at, type: 5, data: ["tag": "fita", "payload": .object(payload)])
    }

    private static func element(_ id: JSON, _ tag: JSON, _ attributes: JSON, _ children: [JSON] = []) -> JSON {
        ["type": 2, "id": id, "tagName": tag, "attributes": attributes, "childNodes": .array(children)]
    }
}

/// Where a finger was, in points, on a screen of this size.
struct Place: Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

// so that an event reads here as it does in the contract
extension JSON: ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
    package init(dictionaryLiteral fields: (String, JSON)...) { self = .object(fields) }
    package init(arrayLiteral items: JSON...) { self = .array(items) }
    package init(stringLiteral text: String) { self = .string(text) }
    package init(integerLiteral number: Int64) { self = .int(number) }
}
