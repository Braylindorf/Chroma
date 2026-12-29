/// PSD ResolutionInfo uses 16.16 pixels per inch on each axis. The two unit codes control
/// how the density and the physical length are displayed, independently of the pixel shape.
package struct PrintResolution: Codable, Sendable {
    package struct Axis: Codable, Sendable, Equatable {
        package let fixedPPI: UInt32
        package let densityUnit: UInt16
        package let lengthUnit: UInt16

        package init(_ fixedPPI: UInt32, densityUnit: UInt16 = 1, lengthUnit: UInt16 = 1) {
            self.fixedPPI = fixedPPI
            self.densityUnit = densityUnit
            self.lengthUnit = lengthUnit
        }

        package var ppi: Double { Double(fixedPPI) / 65536 }
    }

    package let horizontal: Axis
    package let vertical: Axis

    package init(horizontal: Axis, vertical: Axis) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    package var primaryPPI: Double { horizontal.fixedPPI == 0 ? vertical.ppi : horizontal.ppi }
}
