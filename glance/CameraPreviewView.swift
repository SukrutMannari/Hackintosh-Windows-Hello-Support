//
//  CameraPreviewView.swift
//  glance
//


import SwiftUI
import AVFoundation
import AppKit

struct CameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession
    var irImage: CGImage? = nil
    var isIRMode: Bool = false
    var faces: [DetectedFace] = []

    func makeNSView(context: Context) -> PreviewHostView {
        PreviewHostView(session: session)
    }

    func updateNSView(_ nsView: PreviewHostView, context: Context) {
        nsView.update(irImage: irImage, isIRMode: isIRMode, faces: faces)
    }
}

final class PreviewHostView: NSView {
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let irLayer = CALayer()
    private var boxLayers: [CAShapeLayer] = []
    private var isIRMode = false
    private var irImageSize: CGSize = CGSize(width: 640, height: 360)

    init(session: AVCaptureSession) {
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        // .resizeAspectFill crops to fill the view — without it, the sensor's aspect ratio leaves gaps inside a circular mask.
        previewLayer.videoGravity = .resizeAspectFill
        irLayer.contentsGravity = .resizeAspectFill
        irLayer.masksToBounds = true
        irLayer.isHidden = true
        layer?.addSublayer(previewLayer)
        layer?.addSublayer(irLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // bounds+position, not .frame — Core Animation mis-reports .frame once a non-identity transform is applied.
        previewLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        previewLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // Mirror horizontally at the layer level — the capture connection's isVideoMirrored had no effect here.
        previewLayer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))

        irLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        irLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        irLayer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
        CATransaction.commit()
    }

    func update(irImage: CGImage?, isIRMode: Bool, faces: [DetectedFace]) {
        self.isIRMode = isIRMode
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.isHidden = isIRMode
        irLayer.isHidden = !isIRMode
        if isIRMode {
            irLayer.contents = irImage
            if let irImage {
                irImageSize = CGSize(width: irImage.width, height: irImage.height)
            }
        } else {
            irLayer.contents = nil
        }
        CATransaction.commit()
        updateFaceBoxes(faces)
    }

    func updateFaceBoxes(_ faces: [DetectedFace]) {
        boxLayers.forEach { $0.removeFromSuperlayer() }
        let hostLayer: CALayer = isIRMode ? irLayer : previewLayer
        boxLayers = faces.map { face in
            let rect: CGRect
            if isIRMode {
                let norm = face.normalizedBoundingBox
                rect = CGRect(
                    x: norm.origin.x * irLayer.bounds.width,
                    y: norm.origin.y * irLayer.bounds.height,
                    width: norm.width * irLayer.bounds.width,
                    height: norm.height * irLayer.bounds.height
                )
            } else {
                rect = previewLayer.layerRectConverted(fromMetadataOutputRect: face.normalizedBoundingBox)
            }
            let shape = CAShapeLayer()
            shape.path = CGPath(rect: rect, transform: nil)
            shape.strokeColor = NSColor.systemGreen.cgColor
            shape.fillColor = NSColor.clear.cgColor
            shape.lineWidth = 2
            hostLayer.addSublayer(shape)
            return shape
        }
    }
}
