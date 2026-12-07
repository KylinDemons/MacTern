import Foundation

struct LANUPnPDescription: Sendable {
    let name: String?
    let manufacturer: String?

    static func read(from services: Set<LANDeviceInfo.UPnPService>) async -> Self? {
        guard let service = services.min(by: { $0.location.absoluteString < $1.location.absoluteString }) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 3
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        guard let (bytes, response) = try? await session.bytes(from: service.location),
              let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { return nil }
        let limit = 256 * 1024
        guard response.expectedContentLength <= limit else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < limit else { return nil }
                data.append(byte)
            }
        } catch {
            return nil
        }
        guard !String(decoding: data.filter { $0 != 0 }, as: UTF8.self).contains("<!DOCTYPE") else { return nil }
        let parser = XMLParser(data: data)
        let device = Fields()
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = true
        parser.delegate = device
        guard parser.parse(), device.name != nil || device.manufacturer != nil else { return nil }
        return Self(name: device.name, manufacturer: device.manufacturer)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private final class Fields: NSObject, XMLParserDelegate {
        var name: String?
        var manufacturer: String?
        private var path: [String] = []
        private var value = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String]) {
            path.append(elementName)
            value = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if path.count == 3, path[0] == "root", path[1] == "device", value.count < 512 { value += string.prefix(512) }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if path.count == 3, path[0] == "root", path[1] == "device" {
                if elementName == "friendlyName" { name = LANDeviceDiscovery.text(value) }
                if elementName == "manufacturer" { manufacturer = LANDeviceDiscovery.text(value) }
            }
            if !path.isEmpty { path.removeLast() }
            value = ""
        }
    }
}
