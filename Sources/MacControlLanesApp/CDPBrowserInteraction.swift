#if MCL_INTEGRATED_TRANSPORTS
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import MCLBrowserCDP
import MCLBrowserEngine
import MCLContracts

extension CDPBrowserBackendAdapter {
    private func verifiedNode(_ binding: BrowserNodeBinding, action: BrowserNodeAction? = nil) async throws -> Document {
        let doc = try await current(binding.tabID, generation: binding.documentGeneration)
        guard binding.frameGeneration == binding.documentGeneration, doc.frame == binding.frameID else { throw Self.stale }
        let node = try await send("DOM.describeNode", binding.tabID, ["backendNodeId": .int(Int64(binding.backendDOMNodeID))], loader: doc.loader)["node"]
        guard let node, node["backendNodeId"] == .int(Int64(binding.backendDOMNodeID)), node["nodeType"] == .int(1),
              let tag = node["localName"]?.stringValue, !["iframe", "frame", "object", "embed"].contains(tag),
              node["contentDocument"] == nil, node["frameId"].map({ $0 == .string(doc.frame) }) ?? true else { throw Self.stale }
        let attributes = node["attributes"]?.arrayValue ?? []
        guard attributes.count.isMultiple(of: 2) else { throw Self.protected }
        var attrs: [String: String] = [:]
        for index in stride(from: 0, to: attributes.count, by: 2) {
            guard let name = attributes[index].stringValue, let value = attributes[index+1].stringValue else { throw Self.protected }
            attrs[name.lowercased()] = value
        }
        let type = attrs["type"]?.lowercased() ?? "text"
        guard tag != "input" || !["password", "file", "hidden"].contains(type) else { throw Self.protected }
        if let action {
            let ineligible = MCLError(code: .notApplicable, message: "Action does not apply to this control.")
            guard attrs["disabled"] == nil, attrs["inert"] == nil else { throw ineligible }
            switch action {
            case .type(let text):
                guard !isolatedWorker || text.utf8.count <= 16_384 else { throw ineligible }
                let types = isolatedWorker ? ["text", "search", "url", "tel"] : ["text", "search", "email", "url", "tel", "number"]
                guard attrs["readonly"] == nil, tag == "textarea" || (tag == "input" && types.contains(type)) else { throw ineligible }
            case .select(let values): guard tag == "select", !values.isEmpty, values.count == 1 || attrs["multiple"] != nil else { throw ineligible }
            case .check: guard tag == "input", type == "checkbox" else { throw ineligible }
            case .press(let key): guard ["Enter","Tab","Escape","Backspace","Delete","ArrowLeft","ArrowRight","ArrowUp","ArrowDown","Home","End"," "].contains(key) else { throw ineligible }
            default: break
            }
        }
        return doc
    }

    func validate(binding: BrowserNodeBinding, action: BrowserNodeAction?) async throws {
        _ = try await verifiedNode(binding, action: action)
        if action != nil {
            guard await ledger.tabs(clientID: client).contains(where: { $0.handle == binding.tabID && [.created, .createdPopup].contains($0.provenance) }) else {
                throw MCLError(code: .permissionDenied, message: "Node actions need a created tab with a verified main-world binding.")
            }
        }
    }

    func perform(binding: BrowserNodeBinding, action: BrowserNodeAction) async throws -> BrowserWriteOutcome {
        try await validate(binding: binding, action: action)
        let doc = try await verifiedNode(binding), id = binding.tabID
        _ = try await send("Runtime.enable", id)
        let node = try await send("DOM.resolveNode", id, ["backendNodeId": .int(Int64(binding.backendDOMNodeID))], loader: doc.loader)
        guard let object = node["object"]?["objectId"]?.stringValue else { throw Self.stale }
        let arguments: [JSONValue]
        switch action {
        case .click: arguments = [.string("click")]
        case .type(let text): arguments = [.string("type"), .string(text)]
        case .check(let selected): arguments = [.string("check"), .bool(selected)]
        case .select(let options): arguments = [.string("select"), .array(options.map(JSONValue.string))]
        case .hover: arguments = [.string("hover")]
        case .press(let key): arguments = [.string("press"), .string(key)]
        }
        func call(_ function: String, _ args: [JSONValue]) async throws -> JSONValue? {
            let reply = try await send("Runtime.callFunctionOn", id, ["functionDeclaration": .string(function), "objectId": .string(object),
                "arguments": .array(args.map { .object(["value": $0]) }), "returnByValue": .bool(true), "userGesture": .bool(false)], loader: doc.loader)
            return reply["result"]?["value"]
        }
        var dispatched = false
        do {
            try Task.checkCancellation()
            dispatched = true
            let outcome: BrowserWriteOutcome
            if isolatedWorker, [.click, .hover].contains(action) {
                let nodeID: CDPFields = ["backendNodeId": .int(Int64(binding.backendDOMNodeID))]
                _ = try await send("DOM.scrollIntoViewIfNeeded", id, nodeID, loader: doc.loader)
                let model = try await send("DOM.getBoxModel", id, nodeID, loader: doc.loader)
                guard let quad = model["model"]?["content"]?.arrayValue, quad.count == 8,
                      quad.allSatisfy({ $0.doubleValue?.isFinite == true }) else { throw Self.stale }
                let coords = quad.compactMap(\.doubleValue)
                let point: [JSONValue] = [.double((coords[0]+coords[2]+coords[4]+coords[6])/4), .double((coords[1]+coords[3]+coords[5]+coords[7])/4)]
                let hit = "function(x,y){return this.isConnected && this.ownerDocument===document && !this.matches(':disabled') && !this.closest('[inert]') && document.elementFromPoint(x,y)===this}"
                if try await call(hit, point) != .bool(true) { outcome = .failed }
                else {
                    var event: CDPFields = ["type": .string("mouseMoved"), "x": point[0], "y": point[1]]
                    if action == .click {
                        event.merge(["type": .string("mousePressed"), "button": .string("left"), "buttons": .int(1), "clickCount": .int(1)]) { _, new in new }
                        _ = try await send("Input.dispatchMouseEvent", id, event, loader: doc.loader)
                        event["type"] = .string("mouseReleased"); event["buttons"] = .int(0)
                    }
                    _ = try await send("Input.dispatchMouseEvent", id, event, loader: doc.loader)
                    outcome = try await call(hit, point) == .bool(true) ? .ok : .unknown
                }
            } else if isolatedWorker, case .type(let text) = action {
                _ = try await send("DOM.focus", id, ["backendNodeId": .int(Int64(binding.backendDOMNodeID))], loader: doc.loader)
                let editable = "this.isConnected && this.ownerDocument===document && document.activeElement===this && !this.matches(':disabled,[readonly]') && !this.closest('[inert]') && (this instanceof HTMLTextAreaElement || (this instanceof HTMLInputElement && ['text','search','url','tel'].includes(this.type)))"
                if try await call("function(){if(!(\(editable)))return false; this.select();return (\(editable)) && this.selectionStart===0 && this.selectionEnd===this.value.length}", []) != .bool(true) { outcome = .failed }
                else {
                    _ = try await send("Input.insertText", id, ["text": .string(text)], loader: doc.loader)
                    outcome = try await call("function(value){return (\(editable)) && this.value===value}", [.string(text)]) == .bool(true) ? .ok : .unknown
                }
            } else {
              if isolatedWorker, case .press = action {
                  _ = try await send("DOM.focus", id, ["backendNodeId": .int(Int64(binding.backendDOMNodeID))], loader: doc.loader)
              }
              let reply = try await call(Self.nodeAction, arguments)
              switch action {
            case .hover:
                if let point = reply?.arrayValue, point.count == 2 {
                    _ = try await send("Input.dispatchMouseEvent", id, ["type": .string("mouseMoved"), "x": point[0], "y": point[1]], loader: doc.loader)
                    outcome = try await call("function(){return this.isConnected && this.matches(':hover')}", []) == .bool(true) ? .ok : .unknown
                } else { outcome = .failed }
            case .press(let key):
                if reply == .bool(true) {
                    let codes: [String: Int64] = ["Enter":13,"Tab":9,"Escape":27,"Backspace":8,"Delete":46,"ArrowLeft":37,"ArrowUp":38,"ArrowRight":39,"ArrowDown":40,"Home":36,"End":35," ":32]
                    guard let code = codes[key] else { throw Self.stale }
                    var event: CDPFields = ["type": .string("keyDown"), "key": .string(key), "code": .string(key == " " ? "Space" : key), "windowsVirtualKeyCode": .int(code)]
                    _ = try await send("Input.dispatchKeyEvent", id, event, loader: doc.loader)
                    event["type"] = .string("keyUp")
                    _ = try await send("Input.dispatchKeyEvent", id, event, loader: doc.loader)
                    outcome = .unknown
                } else { outcome = .failed }
            default: outcome = reply == .bool(true) ? .ok : reply == .bool(false) ? .failed : .unknown
              }
            }
            _ = try? await send("Runtime.releaseObject", id, ["objectId": .string(object)], loader: doc.loader)
            return outcome
        } catch {
            _ = try? await send("Runtime.releaseObject", id, ["objectId": .string(object)], loader: doc.loader)
            if dispatched { return .unknown }; throw error
        }
    }

    private static let nodeAction = """
    function(action, value) {
      if (!this.isConnected || this.ownerDocument !== document || !(this instanceof HTMLElement) ||
          this.matches(':disabled,input[type=password],input[type=file],input[type=hidden]') || this.closest('[inert]')) return false;
      const box = this.getBoundingClientRect(), x = box.x + box.width/2, y = box.y + box.height/2;
      if (!(box.width && box.height) || !this.contains(document.elementFromPoint(x,y))) return false;
      if (action === 'hover') return [x,y];
      if (action === 'press') return document.activeElement === this;
      if (action === 'click') { this.click(); return true; }
      if (action === 'check') {
        if (!(this instanceof HTMLInputElement) || this.type !== 'checkbox') return false;
        if (this.checked !== value) this.click(); return this.checked === value || null;
      }
      if (action === 'select') {
        if (!(this instanceof HTMLSelectElement) || (!this.multiple && value.length !== 1)) return false;
        if (!value.every(v => [...this.options].some(o => !o.disabled && o.value === v))) return false;
        for (const option of this.options) option.selected = value.includes(option.value);
      } else if (action === 'type') {
        if (this.readOnly || !(this instanceof HTMLTextAreaElement ||
            (this instanceof HTMLInputElement && ['text','search','email','url','tel','number'].includes(this.type)))) return false;
        this.value = value;
      } else return false;
      this.dispatchEvent(new Event('input',{bubbles:true})); this.dispatchEvent(new Event('change',{bubbles:true}));
      if (!this.isConnected) return null;
      return (action === 'type' ? this.value === value : [...this.selectedOptions].length === value.length &&
        [...this.selectedOptions].every(o => value.includes(o.value))) || null;
    }
    """

    func captureViewport(tab: BrowserBackendTab, clip: BrowserNodeBinding?) async throws -> BrowserRaster {
        try await captureViewport(tab: tab, clip: clip, intent: clip == nil ? .nativeViewport : .detail)
    }

    func captureViewport(tab: BrowserBackendTab, clip: BrowserNodeBinding?, intent: BrowserCaptureIntent) async throws -> BrowserRaster {
        guard (intent == .detail) == (clip != nil) else { throw Self.stale }
        let doc = try await current(tab.id, generation: tab.documentGeneration)
        func privacy() async throws {
            let tree = try await safeNodes(id: tab.id, doc: doc)
            guard !tree.isEmpty, !tree.contains(where: { $0["secure"] == .bool(true) || $0["role"]?["value"]?.stringValue?.lowercased().contains("iframe") == true }) else { throw Self.protected }
        }
        try await privacy()
        var fields: CDPFields = ["format": .string(intent.format), "fromSurface": .bool(true), "captureBeyondViewport": .bool(false)]
        if let quality = intent.quality { fields["quality"] = .int(Int64(quality)) }
        var viewport: RectValue?, capture: RectValue?
        if intent != .nativeViewport {
            let view = try await viewportRect(tab.id)
            viewport = view; capture = view
        }
        if let clip {
            guard let viewport, clip.tabID == tab.id, clip.documentGeneration == tab.documentGeneration else { throw Self.stale }
            _ = try await verifiedNode(clip)
            let model = try await send("DOM.getBoxModel", tab.id, ["backendNodeId": .int(Int64(clip.backendDOMNodeID))], loader: doc.loader)
            guard let raw = model["model"]?["border"]?.arrayValue, raw.count == 8,
                  raw.allSatisfy({ $0.doubleValue?.isFinite == true }) else { throw Self.stale }
            let quad = raw.compactMap(\.doubleValue)
            let xs = [quad[0],quad[2],quad[4],quad[6]], ys = [quad[1],quad[3],quad[5],quad[7]]
            let x = xs.min()!, y = ys.min()!, right = xs.max()!, bottom = ys.max()!
            let element = RectValue(x: x + viewport.x, y: y + viewport.y, width: right - x, height: bottom - y)
            guard let padded = intent.clip(element: element, viewport: viewport) else { throw Self.stale }
            capture = padded
        }
        var scale = capture.map { intent.scale(forLongEdge: max($0.width, $0.height)) } ?? 1
        for attempt in 0..<2 {
            if let capture {
                fields["clip"] = .object(["x": .double(capture.x), "y": .double(capture.y), "width": .double(capture.width),
                                          "height": .double(capture.height), "scale": .double(scale)])
            }
            let reply = try await send("Page.captureScreenshot", tab.id, fields, loader: doc.loader)
            if let viewport, try await viewportRect(tab.id) != viewport { throw Self.stale }
            try await privacy()
            guard let encoded = reply["data"]?.stringValue else { throw Self.stale }
            if attempt == 0, intent == .overview, let edge = Self.jpegLongEdge(encoded), intent.scale(forLongEdge: edge) < 1 {
                scale *= intent.scale(forLongEdge: edge)
                continue
            }
            guard encoded.utf8.count <= ((MCLConstants.maxInlineImageBytes + 2) / 3) * 4,
                  let data = Data(base64Encoded: encoded), data.count <= MCLConstants.maxInlineImageBytes else {
                throw MCLError(code: .unsupported, message: "Browser screenshot exceeds the inline budget or is invalid.")
            }
            return try Self.raster(data, intent: intent, origin: clip == nil ? nil : capture)
        }
        throw Self.stale
    }

    private static func jpegLongEdge(_ encoded: String) -> Double? {
        guard let header = Data(base64Encoded: Data(encoded.utf8.prefix(64 * 1024))), header.starts(with: [0xff, 0xd8]),
              let source = CGImageSourceCreateWithData(header as CFData, nil), CGImageSourceGetType(source) as String? == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_777_216 else { return nil }
        return Double(max(width, height))
    }

    private func viewportRect(_ tabID: String) async throws -> RectValue {
        let layout = try await send("Page.getLayoutMetrics", tabID)
        guard let view = layout["cssVisualViewport"], view["scale"]?.doubleValue == 1, view["zoom"].map({ $0.doubleValue == 1 }) ?? true,
              let left = view["pageX"]?.doubleValue, let top = view["pageY"]?.doubleValue,
              let width = view["clientWidth"]?.doubleValue, let height = view["clientHeight"]?.doubleValue,
              left.isFinite, top.isFinite, width > 0, height > 0, width.isFinite, height.isFinite else { throw Self.stale }
        return RectValue(x: left, y: top, width: width, height: height)
    }

    private static func raster(_ data: Data, intent: BrowserCaptureIntent, origin: RectValue?) throws -> BrowserRaster {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetType(source) as String? == "public." + intent.format,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_777_216,
              intent != .overview || max(width, height) <= 640,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Self.protected }
        var pixels = Data(count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let graphics = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Self.protected }
            graphics.setBlendMode(.copy); graphics.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let rgba = bytes.bindMemory(to: UInt8.self)
            for offset in stride(from: 0, to: rgba.count, by: 4) {
                let alpha = Int(rgba[offset + 3])
                guard alpha > 0, alpha < 255 else { continue }
                for channel in offset..<(offset + 3) { rgba[channel] = UInt8(clamping: (Int(rgba[channel]) * 255 + alpha / 2) / alpha) }
            }
        }
        return BrowserRaster(data: data, mimeType: "image/" + intent.format, width: width, height: height, pixelSHA256: SHA256.hash(data: pixels), cropOrigin: origin)
    }
}
#endif
