//
//  HoverPointerStyle.swift
//  ExcalidrawZ
//
//  Created by Dove Zachary on 8/19/25.
//

import SwiftUI
// MARK: - 基础方向类型（与 PointerStyle 的 directions 语义对齐）

/// 水平方向集合：列/竖向分割线的可调整方向
@frozen public struct HDir: OptionSet, Sendable, Hashable {
    public let rawValue: Int8
    @inlinable public init(rawValue: Int8) { self.rawValue = rawValue }

    public static let leading  = Self(rawValue: 1 << 0)
    public static let trailing = Self(rawValue: 1 << 1)
    public static let both: Self = [.leading, .trailing]
}

/// 垂直方向集合：行/横向分割线的可调整方向
@frozen public struct VDir: OptionSet, Sendable, Hashable {
    public let rawValue: Int8
    @inlinable public init(rawValue: Int8) { self.rawValue = rawValue }

    public static let up   = Self(rawValue: 1 << 0)
    public static let down = Self(rawValue: 1 << 1)
    public static let both: Self = [.up, .down]
}

/// 框选缩放方向集合：是否可向内/向外缩放，语义对应 SwiftUI.FrameResizeDirection.Set
@frozen public struct FrameResizeDir: OptionSet, Sendable, Hashable {
    public let rawValue: Int8
    @inlinable public init(rawValue: Int8) { self.rawValue = rawValue }

    /// 允许向内（缩小）调整
    public static let inward  = Self(rawValue: 1 << 0)
    /// 允许向外（放大）调整
    public static let outward = Self(rawValue: 1 << 1)
    /// 允许双向调整
    public static let all: Self = [.inward, .outward]
}

/// 框选缩放的“抓取点”位置，语义对应 SwiftUI.FrameResizePosition
@frozen public enum FrameResizePos: Int8, CaseIterable, Sendable {
    case top
    case bottom
    case leading
    case trailing
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing
}

// MARK: - 统一指针样式抽象（能力面与 SwiftUI.PointerStyle 对齐）

@frozen public enum CursorStyle: Sendable, Equatable {
    /// 平台默认样式（macOS 为箭头）
    case `default`

    /// 水平文本插入/选择（I-beam 横向）
    case horizontalText
    /// 垂直文本插入/选择（I-beam 竖向）
    case verticalText

    /// 矩形/精确选区（十字准星）
    case rectSelection

    /// 可拖拽但未按下（张开手）
    case grabIdle
    /// 正在拖拽（握拳）
    case grabActive

    /// 链接/可点击（手指）
    case link

    /// 可放大（放大镜+）
    case zoomIn
    /// 可缩小（放大镜−）
    case zoomOut

    /// 列（竖向分割）尺寸调整
    case columnResize(directions: HDir)
    /// 行（横向分割）尺寸调整
    case rowResize(directions: VDir)

    /// 框选边/角尺寸调整
    case frameResize(position: FrameResizePos, directions: FrameResizeDir)
}
    
