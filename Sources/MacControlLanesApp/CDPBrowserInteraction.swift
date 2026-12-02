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
            case .type:
                guard attrs["readonly"] == nil, tag == "textarea" || (tag == "input" && ["text","search","email","url","tel","number"].contains(type)) else { throw ineligible }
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
            let reply = try await call(Self.nodeAction, arguments)
            let outcome: BrowserWriteOutcome
            switch action {
            case .hover:
                if let point = reply?.arrayValue, point.count == 2 {
                    _ = try await send("Input.dispatchMouseEvent", id, ["type": .string("mouseMoved"), "x": point[0], "y": point[1]], loader: doc.loader)
                    outcome = try await call("function(){return this.isConnected && this.matches(':hover')}", []) == .bool(true) ? .ok : .unknown
                } else { outcome = .failed }
            case .press(let key):
                if reply == .bool(true) {
                    _ = try await send("Input.dispatchKeyEvent", id, ["type": .string("keyDown"), "key": .string(key)], loader: doc.loader)
                    _ = try await send("Input.dispatchKeyEvent", id, ["type": .string("keyUp"), "key": .string(key)], loader: doc.loader)
                    outcome = .unknown
                } else { outcome = .failed }
            default: outcome = reply == .bool(true) ? .ok : reply == .bool(false) ? .failed : .unknown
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
        let doc = try await current(tab.id, generation: tab.documentGeneration)
        func privacy() async throws {
            let tree = try await safeNodes(id: tab.id, doc: doc)
            guard !tree.isEmpty, !tree.contains(where: { $0["secure"] == .bool(true) || $0["role"]?["value"]?.stringValue?.lowercased().contains("iframe") == true }) else { throw Self.protected }
        }
        try await privacy()
        var fields: CDPFields = ["format": .string("png"), "fromSurface": .bool(true), "captureBeyondViewport": .bool(false)]
        var origin: RectValue?
        if let clip {
            guard clip.tabID == tab.id, clip.documentGeneration == tab.documentGeneration else { throw Self.stale }
            _ = try await verifiedNode(clip)
            let model = try await send("DOM.getBoxModel", tab.id, ["backendNodeId": .int(Int64(clip.backendDOMNodeID))], loader: doc.loader)
            let layout = try await send("Page.getLayoutMetrics", tab.id)
            guard let quad = model["model"]?["border"]?.arrayValue?.compactMap(\.doubleValue), quad.count == 8,
                  let view = layout["cssVisualViewport"], let width = view["clientWidth"]?.doubleValue, let height = view["clientHeight"]?.doubleValue,
                  let left = view["pageX"]?.doubleValue, let top = view["pageY"]?.doubleValue, view["scale"]?.doubleValue == 1 else { throw Self.stale }
            let xs = [quad[0],quad[2],quad[4],quad[6]], ys = [quad[1],quad[3],quad[5],quad[7]]
            let x = xs.min()!, y = ys.min()!, right = xs.max()!, bottom = ys.max()!
            guard x >= 0, y >= 0, right <= width, bottom <= height, right > x, bottom > y else { throw Self.stale }
            origin = RectValue(x: x + left, y: y + top, width: right - x, height: bottom - y)
            fields["clip"] = .object(["x": .double(x + left), "y": .double(y + top), "width": .double(right-x), "height": .double(bottom-y), "scale": .int(1)])
        }
        let reply = try await send("Page.captureScreenshot", tab.id, fields, loader: doc.loader)
        try await privacy()
        guard let encoded = reply["data"]?.stringValue, encoded.utf8.count <= ((MCLConstants.maxInlineImageBytes + 2) / 3) * 4,
              let png = Data(base64Encoded: encoded), png.count <= MCLConstants.maxInlineImageBytes else { throw Self.protected }
        return try Self.raster(png, origin: origin)
    }

    static func raster(_ png: Data, origin: RectValue?) throws -> BrowserRaster {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil), CGImageSourceGetType(source) as String? == "public.png",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_777_216,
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
        return BrowserRaster(png: png, width: width, height: height, pixelSHA256: SHA256.hash(data: pixels), cropOrigin: origin)
    }
}
#endif
