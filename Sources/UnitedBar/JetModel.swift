import AppKit
import OSLog
import SceneKit

actor JetModel {
  private let session: URLSession
  private var rendered: [String: Data] = [:]

  private static let infoEndpoint = URL(
    string:
      "https://flightpath3d.united.com/fp3d_fcgi-php/portal/public/index.php")!
  private static let modelBase = URL(
    string:
      "https://flightpath3d.united.com/fp3d_config/config/common/download/jetlayer/web/"
  )!

  init(session: URLSession) {
    self.session = session
  }

  func image(tailNumber: String) async throws -> Data {
    let model = try await modelName(tailNumber: tailNumber)
    if let data = rendered[model] { return data }

    let directory = try Self.cacheDirectory()
      .appendingPathComponent((model as NSString).deletingPathExtension)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true)

    do {
      let objectURL = try await download(model, into: directory)
      let data = try Self.render(objectURL)
      rendered[model] = data

      return data
    } catch let error as URLError {
      throw error
    } catch JetError.unavailable {
      throw JetError.unavailable
    } catch {
      // Bad content would fail the same way on every launch
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  private struct Info: Decodable {
    let model: String
  }

  private func modelName(tailNumber: String) async throws -> String {
    var components = URLComponents(
      url: Self.infoEndpoint, resolvingAgainstBaseURL: false)!
    components.queryItems = [
      URLQueryItem(name: "_url", value: "/index/getJetInfo"),
      URLQueryItem(name: "tailNumber", value: tailNumber),
    ]

    let (data, response) = try await session.data(from: components.url!)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw JetError.unavailable
    }

    let info = try JSONDecoder().decode(Info.self, from: data)
    guard isPlainFileName(info.model), info.model.hasSuffix(".obj") else {
      throw JetError.unavailable
    }

    return info.model
  }

  // ModelIO looks for materials and textures next to the OBJ
  private func download(_ model: String, into directory: URL) async throws
    -> URL
  {
    let objectURL = try await fetch(model, into: directory)

    let materials = try references(in: objectURL, prefixes: ["mtllib"])
    for material in materials {
      let materialURL = try await fetch(material, into: directory)
      for texture in try references(
        in: materialURL, prefixes: ["map_Kd", "map_Ka"])
      {
        _ = try await fetch(texture, into: directory)
      }
    }

    return objectURL
  }

  private func fetch(_ name: String, into directory: URL) async throws -> URL {
    let destination = directory.appendingPathComponent(name)
    if FileManager.default.fileExists(atPath: destination.path) {
      return destination
    }

    let (data, response) = try await session.data(
      from: Self.modelBase.appendingPathComponent(name))
    guard let http = response as? HTTPURLResponse, http.statusCode == 200
    else {
      throw JetError.unavailable
    }

    // Captive portals answer 200 with an HTML page
    let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
    guard !contentType.localizedCaseInsensitiveContains("html"),
      Self.looksValid(data, name: name)
    else {
      throw JetError.badContent(name)
    }

    try data.write(to: destination, options: .atomic)
    Logger.flight.info(
      "jet \(name, privacy: .public) \(data.count, privacy: .public) bytes")

    return destination
  }

  private static func looksValid(_ data: Data, name: String) -> Bool {
    switch (name as NSString).pathExtension.lowercased() {
    case "png": return data.starts(with: [0x89, 0x50, 0x4E, 0x47])
    case "jpg", "jpeg": return data.starts(with: [0xFF, 0xD8, 0xFF])
    case "obj": return contains(data, "\nv ")
    case "mtl": return contains(data, "newmtl")
    default: return !data.isEmpty
    }
  }

  private static func contains(_ data: Data, _ marker: String) -> Bool {
    data.range(of: Data(marker.utf8)) != nil
  }

  // Names from the network become paths
  private func references(in file: URL, prefixes: Set<String>) throws
    -> [String]
  {
    let text = try String(contentsOf: file, encoding: .utf8)
    var names: Set<String> = []

    for line in text.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: " ", omittingEmptySubsequences: true)
      guard fields.count == 2,
        prefixes.contains(fields[0].trimmingCharacters(in: .whitespaces))
      else { continue }

      let name = String(fields[1]).trimmingCharacters(in: .whitespaces)
      guard isPlainFileName(name) else { throw JetError.unavailable }

      names.insert(name)
    }

    return names.sorted()
  }

  private func isPlainFileName(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix(".")
      && (name as NSString).lastPathComponent == name
  }

  private static func cacheDirectory() throws -> URL {
    let directory = try FileManager.default
      .url(
        for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil,
        create: true
      )
      .appendingPathComponent(Bundle.main.bundleIdentifier ?? "UnitedBar")
      .appendingPathComponent("jets")
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true)

    return directory
  }

  // Models are Y-up with the nose toward +Z, so a camera at -X faces it right
  private static func render(_ objectURL: URL) throws -> Data {
    let scene = try SCNScene(url: objectURL)
    scene.background.contents = NSColor.clear

    let (low, high) = scene.rootNode.boundingBox
    let center = SCNVector3(
      (low.x + high.x) / 2, (low.y + high.y) / 2, (low.z + high.z) / 2)
    let radius = max(high.x - low.x, high.z - low.z) / 2
    let fieldOfView: CGFloat = 24
    let distance = radius / tan(fieldOfView / 2 * .pi / 180)

    let camera = SCNNode()
    camera.camera = SCNCamera()
    camera.camera?.fieldOfView = fieldOfView
    camera.camera?.zFar = Double(distance * 4)
    camera.position = SCNVector3(
      center.x - 0.62 * distance, center.y + 0.30 * distance,
      center.z + 0.72 * distance)
    camera.look(at: center)
    scene.rootNode.addChildNode(camera)

    let ambient = SCNNode()
    ambient.light = SCNLight()
    ambient.light?.type = .ambient
    ambient.light?.intensity = 550
    scene.rootNode.addChildNode(ambient)

    let sun = SCNNode()
    sun.light = SCNLight()
    sun.light?.type = .directional
    sun.light?.intensity = 900
    sun.eulerAngles = SCNVector3(-1.0, -0.6, 0)
    scene.rootNode.addChildNode(sun)

    let renderer = SCNRenderer(
      device: MTLCreateSystemDefaultDevice(), options: nil)
    renderer.scene = scene
    renderer.pointOfView = camera

    let snapshot = renderer.snapshot(
      atTime: 0, with: CGSize(width: 1400, height: 800),
      antialiasingMode: .multisampling4X)
    guard
      let image = snapshot.cgImage(
        forProposedRect: nil, context: nil, hints: nil),
      let cropped = trimmed(image),
      let data = NSBitmapImageRep(cgImage: cropped).representation(
        using: .png, properties: [:])
    else {
      throw JetError.renderFailed
    }

    return data
  }

  private static func trimmed(_ image: CGImage) -> CGImage? {
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)

    let isDrawn = pixels.withUnsafeMutableBytes { buffer in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height,
          bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }

      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard isDrawn else { return nil }

    var minX = width
    var minY = height
    var maxX = -1
    var maxY = -1
    for y in 0..<height {
      for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 8 {
        minX = min(minX, x)
        maxX = max(maxX, x)
        minY = min(minY, y)
        maxY = max(maxY, y)
      }
    }
    guard maxX >= minX, maxY >= minY else { return nil }

    let margin = 4
    let rect = CGRect(
      x: minX - margin, y: minY - margin,
      width: maxX - minX + 1 + margin * 2,
      height: maxY - minY + 1 + margin * 2)

    return image.cropping(to: rect)
  }
}

enum JetError: Error {
  case unavailable
  case badContent(String)
  case renderFailed
}
