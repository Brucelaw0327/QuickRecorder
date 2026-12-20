//
//  HDRScreenshot.swift
//  QuickRecorder
//
//  HDR screenshot pipeline (fork addition by Brucelaw0327):
//    ScreenCaptureKit hdrImage -> PQ16 TIFF -> HDR2gainmapCLI -> ISO 21496-1 gain map HEIC
//
//  SCScreenshotManager.captureScreenshot (with hdrImage) requires macOS 26.0+.
//  The display must actually be showing HDR content at capture time.
//
//  Two modes:
//    .fullScreen  - capture the first display directly (original behaviour)
//    .area        - show QuickRecorder's area selector, crop the HDR frame to the
//                   chosen rect, then run the same gain-map pipeline
//

import Foundation
import AppKit
import CoreGraphics
import CoreImage
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

enum HDRShotError: LocalizedError {
    case needsMacOS26
    case noDisplay
    case noHDRFrame
    case noArea
    case cliMissing
    case conversionFailed(String)

    var errorDescription: String? {
        switch self {
        case .needsMacOS26: return "HDR screenshot requires macOS 26 or later".local
        case .noDisplay:    return "No display found".local
        case .noHDRFrame:   return "No HDR frame — play HDR content on screen first".local
        case .noArea:       return "No area selected".local
        case .cliMissing:   return "HDR2gainmapCLI not found in app bundle".local
        case .conversionFailed(let s): return "HDR conversion failed: \(s)".local
        }
    }
}

// Key-capable panel so Return/Esc reach SwiftUI's keyboard shortcuts.
private class HDRPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// Small confirmation panel shown above the area-selection overlay.
@available(macOS 26.0, *)
struct HDRAreaPanel: View {
    var onCapture: () -> Void
    var onCancel: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Text("HDR Screenshot — Drag to select area".local)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Button("Cancel".local) { onCancel() }
                .keyboardShortcut(.cancelAction)
            Button("Capture".local) { onCapture() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .frame(width: 430)
    }
}

final class HDRScreenshot {
    static let shared = HDRScreenshot()
    private init() {}

    /// Full-screen HDR screenshot, invoked directly from a hotkey.
    func capture() {
        guard #available(macOS 26.0, *) else {
            Self.alert(HDRShotError.needsMacOS26.localizedDescription)
            return
        }
        Task.detached {
            do {
                let url = try await self.captureHDR(area: nil, display: nil)
                await MainActor.run { SCContext.showPreview(path: url.path) }
            } catch {
                await MainActor.run { Self.alert(error.localizedDescription) }
            }
        }
    }

    /// Area HDR screenshot: show the selector, then crop the HDR frame to the chosen rect.
    func captureArea() {
        guard #available(macOS 26.0, *) else {
            Self.alert(HDRShotError.needsMacOS26.localizedDescription)
            return
        }
        DispatchQueue.main.async { self.presentAreaSelector() }
    }

    @available(macOS 26.0, *)
    private func presentAreaSelector() {
        guard let scDisplay = SCContext.getSCDisplayWithMouse(),
              let screen = scDisplay.nsScreen else {
            Self.alert(HDRShotError.noDisplay.localizedDescription)
            return
        }

        let overlay = ScreenshotWindow(
            contentRect: screen.frame,
            backing: .buffered, defer: false,
            size: NSSize(width: 600, height: 450), force: false
        )
        overlay.title = "HDR Area Shot".local
        overlay.orderFrontRegardless()

        let panelW: CGFloat = 430
        let panelH: CGFloat = 56
        let panelRect = NSRect(
            x: (screen.frame.width - panelW) / 2 + screen.frame.minX,
            y: screen.visibleFrame.minY + 80,
            width: panelW, height: panelH
        )
        let panel = HDRPanel(contentRect: panelRect, styleMask: [.fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "HDR Area Shot".local
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces]
        panel.level = .screenSaver
        panel.contentView = NSHostingView(rootView: HDRAreaPanel(
            onCapture: { [weak self] in
                guard let area = SCContext.screenArea else { return }
                Self.dismiss(overlay: overlay, panel: panel)
                guard let self = self else { return }
                Task.detached {
                    do {
                        let url = try await self.captureHDR(area: area, display: scDisplay)
                        await MainActor.run { SCContext.showPreview(path: url.path) }
                    } catch {
                        await MainActor.run { Self.alert(error.localizedDescription) }
                    }
                }
            },
            onCancel: {
                Self.dismiss(overlay: overlay, panel: panel)
            }
        ))
        panel.orderFront(self)
        panel.makeKey()
    }

    private static func dismiss(overlay: NSWindow?, panel: NSWindow?) {
        overlay?.close()
        panel?.close()
        AppDelegate.shared.stopGlobalMouseMonitor()
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private static func alert(_ message: String) {
        let a = NSAlert()
        a.messageText = "HDR Screenshot".local
        a.informativeText = message
        a.addButton(withTitle: "OK".local)
        a.runModal()
    }

    @available(macOS 26.0, *)
    private func captureHDR(area: NSRect?, display: SCDisplay?) async throws -> URL {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let targetDisplay: SCDisplay
        if let display = display {
            targetDisplay = display
        } else if let first = content.displays.first {
            targetDisplay = first
        } else {
            throw HDRShotError.noDisplay
        }
        let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])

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
        let image: CIImage
        if let area = area {
            guard area.width > 1, area.height > 1 else { throw HDRShotError.noArea }
            // area is in screen-local points (bottom-left origin); hdrImage is in pixels.
            let scale = CGFloat(hdr.width) / targetDisplay.frame.width
            let crop = CGRect(
                x: area.origin.x * scale,
                y: area.origin.y * scale,
                width: area.width * scale,
                height: area.height * scale
            ).integral
            NSLog("[HDRShot] crop area=%@ scale=%f -> %@", NSStringFromRect(area), scale, NSStringFromRect(crop))
            image = ci.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.origin.x, y: -crop.origin.y))
        } else {
            image = ci
        }
        try CIContext().writeTIFFRepresentation(of: image, to: tiffURL, format: .RGBA16, colorSpace: pq)

        // Output path: same save directory as recordings
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let dir = UserDefaults.standard.string(forKey: "saveDirectory") ?? (NSHomeDirectory() + "/Desktop")
        let stamp = fmt.string(from: Date())
        let outURL = URL(fileURLWithPath: dir)
            .appendingPathComponent(area == nil ? "HDRShot at \(stamp).heic" : "HDRShot Area at \(stamp).heic")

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
