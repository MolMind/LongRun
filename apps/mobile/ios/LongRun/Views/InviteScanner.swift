import AVFoundation
import SwiftUI
import VisionKit

struct InviteScanner: UIViewControllerRepresentable {
    var scanned: (String) -> Void
    var unavailable: () -> Void

    static func canScan() async -> Bool {
        guard DataScannerViewController.isSupported else { return false }
        let authorized = await AVCaptureDevice.requestAccess(for: .video)
        return authorized && DataScannerViewController.isAvailable
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
            recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
            isGuidanceEnabled: true, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        Task { @MainActor in
            do { try scanner.startScanning() } catch { unavailable() }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let parent: InviteScanner
        var finished = false
        init(parent: InviteScanner) { self.parent = parent }

        func dataScanner(
            _ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            guard !finished else { return }
            for case .barcode(let barcode) in addedItems {
                if let value = barcode.payloadStringValue {
                    finished = true
                    scanner.stopScanning()
                    parent.scanned(value)
                    return
                }
            }
        }

        func dataScanner(
            _ scanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            if !finished { parent.unavailable() }
        }
    }
}
