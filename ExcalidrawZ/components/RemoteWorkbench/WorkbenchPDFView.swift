//
//  WorkbenchPDFView.swift
//  ExcalidrawZ
//
//  A PDFKit view for the PDF preview, one page at a time, bound to the page shown.
//

import SwiftUI
import PDFKit

final class PDFPageObserver {
    var currentPage: Binding<Int>
    private var token: NSObjectProtocol?

    init(currentPage: Binding<Int>) {
        self.currentPage = currentPage
    }

    func observe(_ pdfView: PDFView) {
        stopObserving()
        token = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged, object: pdfView, queue: .main
        ) { [weak self, weak pdfView] _ in
            guard let self, let pdfView,
                  let document = pdfView.document,
                  let page = pdfView.currentPage else { return }
            let index = document.index(for: page)
            if index != NSNotFound, index != self.currentPage.wrappedValue {
                self.currentPage.wrappedValue = index
            }
        }
    }

    func stopObserving() {
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil
    }

    deinit { stopObserving() }
}

struct PDFViewRepresentable: UIViewRepresentable {
    let document: PDFDocument
    @Binding var currentPage: Int

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.document = document
        pdfView.autoScales = true
        pdfView.displayMode = .singlePage
        pdfView.displayDirection = .vertical

        context.coordinator.observe(pdfView)

        return pdfView
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        context.coordinator.currentPage = $currentPage
        // Update current page when binding changes
        guard let page = document.page(at: currentPage),
              uiView.currentPage != page else { return }
        uiView.go(to: page)
    }

    func makeCoordinator() -> PDFPageObserver { PDFPageObserver(currentPage: $currentPage) }

    static func dismantleUIView(_ uiView: PDFView, coordinator: PDFPageObserver) {
        coordinator.stopObserving()
    }
}
