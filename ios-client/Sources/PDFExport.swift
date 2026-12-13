import Foundation
import UIKit
import SwiftUI

enum PDFExporter {
    static func export(_ presentation: Presentation) async throws -> URL {
        let name = presentation.title.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(Int(Date().timeIntervalSince1970)).pdf")
        let bounds = CGRect(x: 0, y: 0, width: 1024, height: 768)
        var mediaBox = bounds
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw YktError.message("无法创建 PDF 文件")
        }
        // 逐页加载、逐页绘制：任意时刻只保留一张解码后的图片，
        // 避免把整套（最多 300 张）课件图片同时读进内存导致被系统杀掉。
        for slide in presentation.slides {
            let image = try await SlideCache.shared.image(for: slide.cover)
            autoreleasepool {
                context.beginPDFPage(nil)
                context.saveGState()
                // UIKit 绘制原点在左上角，PDF 页面原点在左下角，先翻转一次。
                context.translateBy(x: 0, y: bounds.height)
                context.scaleBy(x: 1, y: -1)
                UIGraphicsPushContext(context)
                let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
                let width = image.size.width * scale
                let height = image.size.height * scale
                image.draw(in: CGRect(x: (bounds.width - width) / 2,
                                      y: (bounds.height - height) / 2,
                                      width: width, height: height))
                UIGraphicsPopContext()
                context.restoreGState()
                context.endPDFPage()
            }
        }
        context.closePDF()
        return url
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
