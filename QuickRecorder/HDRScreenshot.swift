//
//  HDRScreenshot.swift
//  QuickRecorder
//
//  HDR screenshot pipeline (fork addition by Brucelaw0327):
//    ScreenCaptureKit hdrImage -> PQ16 TIFF -> HDR2gainmapCLI -> ISO 21496-1 gain map HEIC
//
//  ScreenCaptureKit's SCScreenshotManager is macOS 14+; the HDR variant (hdrImage)
//  requires the display to actually be showing HDR content at capture time.
//

import Foundation
import AppKit
import CoreGraphics
import CoreImage
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

enum HDRShotError: LocalizedError {
    case needsMacOS14
    case noDisplay
    case noHDRFrame
    case cliMissing
    case conversionFailed(String)

    var errorDescription: String? {
        switch self {
        case .needsMacOS14: return "HDR screenshot requires macOS 14 or later".local
        case .noDisplay:    return "No display found".local
        case .noHDRFrame:   return "No HDR frame — play HDR content on screen first".local
        case .cliMissing:   return "HDR2gainmapCLI not found in app bundle".local
        case .conversionFailed(let s): return "HDR conversion failed: \(s)".local
        }
    }
}

final class HDRScreenshot {
    static let shared = HDRScreenshot()
    private init() {}

    /// Called from a keyboard shortcut / menu action. Runs capture on a background task.
    func capture() {
        guard #available(macOS 14.0, *) else {
            Self.alert(HDRShotError.needsMacOS14.localizedDescription)
            return
        }
        Task.detached {
            do {
                let url = try await self.captureHDR()
                await MainActor.run {
                    SCContext.showPreview(path: url.path)
                }
            } catch {
                await MainActor.run {
                    Self.alert(error.localizedDescription)
                }
            }
        }
    }

    private static func alert(_ message: String) {
        let a = NSAlert()
        a.messageText = "HDR Screenshot".local
        a.informativeText = message
        a.addButton(withTitle: "OK".local)
        a.runModal()
    }

    @available(macOS 14.0, *)
    private func captureHDR() async throws -> URL {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw HDRShotError.noDisplay }
        let filter = SCContentFilter(display: display, excludingWindows: [])

        let cfg = SCScreenshotConfiguration()
        let heicType = UTTypeReference("public.heic")!   // strong ref: contentType is unowned
        cfg.contentType = heicType
        cfg.dynamicRange = .bothSDRAndHDR
        cfg.displayIntent = .local

        let output: SCScreenshotOutput = try await withCheckedThrowingContinuation { cont in
            SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: cfg) { out, err in
                if let e = err { cont.resume(throwing: e) }
                else if let o = out { cont.resume(returning: o) }
                else { cont.resume(throwing: HDRShotError.noHDRFrame) }
            }
        }
        guard let hdr = output.hdrImage else { throw HDRShotError.noHDRFrame }
        NSLog("[HDRShot] captured hdrImage %dx%d cs=%@", hdr.width, hdr.height, (hdr.colorSpace?.name as String?) ?? "nil")

        // Work in a temp dir; cleaned up on return.
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("HDRShot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // extended-range float -> BT.2100 PQ 16-bit TIFF
        let tiffURL = tmp.appendingPathComponent("frame-pq16.tiff")
        let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
        let ci = CIImage(cgImage: hdr)
        try CIContext().writeTIFFRepresentation(of: ci, to: tiffURL, format: .RGBA16, colorSpace: pq)

        // Output path: same save directory as recordings
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let dir = UserDefaults.standard.string(forKey: "saveDirectory") ?? (NSHomeDirectory() + "/Desktop")
        let outURL = URL(fileURLWithPath: dir)
            .appendingPathComponent("HDRShot at \(fmt.string(from: Date())).heic")

        // Locate bundled CLI
        guard let cli = Bundle.main.url(forResource: "HDR2gainmapCLI", withExtension: nil),
              FileManager.default.fileExists(atPath: cli.path) else {
            throw HDRShotError.cliMissing
        }
        // Resources may drop the executable bit; restore it before launch.
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

        let proc = Process()
        proc.executableURL = cli
        proc.arguments = [tiffURL.path, outURL.path, "--auto", "--verify"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        let log = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        NSLog("[HDRShot] CLI log:\n%@", log)
        guard proc.terminationStatus == 0 else {
            throw HDRShotError.conversionFailed("exit \(proc.terminationStatus)")
        }
        return outURL
    }
}
