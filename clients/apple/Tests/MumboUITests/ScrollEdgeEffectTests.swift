import SwiftUI
import XCTest
@testable import MumboUI

final class ScrollEdgeEffectTests: XCTestCase {
    func testScrollEdgeStyleCases() {
        XCTAssertEqual(
            MumboScrollEdgeStyle.allCases,
            [.soft, .hard, .automatic, .hidden]
        )
        XCTAssertEqual(MumboScrollEdgeStyle.soft.rawValue, "soft")
        XCTAssertEqual(MumboScrollEdgeStyle.hard.rawValue, "hard")
        XCTAssertEqual(MumboScrollEdgeStyle.automatic.rawValue, "automatic")
        XCTAssertEqual(MumboScrollEdgeStyle.hidden.rawValue, "hidden")
    }

    func testModifierDefaultsAndHiddenSemantics() {
        let defaultModifier = MumboScrollEdgeEffectModifier()
        XCTAssertEqual(defaultModifier.edges, [.top, .bottom])
        XCTAssertEqual(defaultModifier.style, .soft)
        XCTAssertTrue(defaultModifier.hasContent)
        XCTAssertFalse(defaultModifier.isHidden)

        let emptySoft = MumboScrollEdgeEffectModifier(edges: [.top, .bottom], style: .soft, hasContent: false)
        XCTAssertTrue(emptySoft.isHidden)

        let explicitHidden = MumboScrollEdgeEffectModifier(edges: [.leading, .trailing], style: .hidden, hasContent: true)
        XCTAssertTrue(explicitHidden.isHidden)

        let hardVisible = MumboScrollEdgeEffectModifier(edges: .top, style: .hard, hasContent: true)
        XCTAssertFalse(hardVisible.isHidden)

        let automaticVisible = MumboScrollEdgeEffectModifier(edges: .bottom, style: .automatic, hasContent: true)
        XCTAssertFalse(automaticVisible.isHidden)
    }

    func testChannelTopScrollEdgeModifierDelegationSemantics() {
        let alwaysTransparent = ChannelTopScrollEdgeModifier(alwaysTransparent: true, hasContent: true)
        XCTAssertEqual(alwaysTransparent.delegatedModifier.edges, .top)
        XCTAssertEqual(alwaysTransparent.delegatedModifier.style, .hidden)
        XCTAssertFalse(alwaysTransparent.delegatedModifier.hasContent)
        XCTAssertTrue(alwaysTransparent.delegatedModifier.isHidden)

        let emptyContent = ChannelTopScrollEdgeModifier(alwaysTransparent: false, hasContent: false)
        XCTAssertEqual(emptyContent.delegatedModifier.edges, .top)
        XCTAssertEqual(emptyContent.delegatedModifier.style, .automatic)
        XCTAssertFalse(emptyContent.delegatedModifier.hasContent)
        XCTAssertTrue(emptyContent.delegatedModifier.isHidden)

        let populatedContent = ChannelTopScrollEdgeModifier(alwaysTransparent: false, hasContent: true)
        XCTAssertEqual(populatedContent.delegatedModifier.edges, .top)
        XCTAssertEqual(populatedContent.delegatedModifier.style, .soft)
        XCTAssertTrue(populatedContent.delegatedModifier.hasContent)
        XCTAssertFalse(populatedContent.delegatedModifier.isHidden)
    }

    @MainActor
    func testViewExtensionConstructsWithoutCrashAcrossStylesAndAxes() {
        for style in MumboScrollEdgeStyle.allCases {
            _ = ScrollView {
                Text("Vertical \(style.rawValue)")
            }
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: style, hasContent: true)

            _ = ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Text("Horizontal \(style.rawValue)")
                }
            }
            .mumboScrollEdgeEffect(edges: [.leading, .trailing], style: style, hasContent: false)
        }

        _ = ScrollView {
            Text("Legacy wrapper")
        }
        .modifier(ChannelTopScrollEdgeModifier(hasContent: true))

        _ = ScrollView {
            Text("Default args")
        }
        .mumboScrollEdgeEffect()
    }

    #if compiler(>=6.2)
    func testNativeScrollEdgeStyleMapping() {
        if #available(iOS 26.0, macOS 26.0, *) {
            XCTAssertNotNil(MumboScrollEdgeEffectModifier(style: .soft).nativeScrollEdgeStyle)
            XCTAssertNotNil(MumboScrollEdgeEffectModifier(style: .hard).nativeScrollEdgeStyle)
            XCTAssertNotNil(MumboScrollEdgeEffectModifier(style: .automatic).nativeScrollEdgeStyle)
            XCTAssertNil(MumboScrollEdgeEffectModifier(style: .hidden).nativeScrollEdgeStyle)
        }
    }
    #endif
}
