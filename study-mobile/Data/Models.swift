import Foundation

enum Gender: String, CaseIterable {
    case male, female
    var label: String { self == .male ? "Nam" : "Nữ" }
}

enum PhotoCategory: String, CaseIterable {
    case patient, prescription, serum_zinc

    var label: String {
        switch self {
        case .patient: return "Ảnh bệnh nhân"
        case .prescription: return "Ảnh toa thuốc"
        case .serum_zinc: return "CS kẽm huyết thanh"
        }
    }
    /// Sub-folder under Documents/public where files of this category live.
    var folder: String {
        switch self {
        case .patient: return "patients"
        case .prescription: return "prescriptions"
        case .serum_zinc: return "serum_zinc"
        }
    }
}

enum TimePoint: String, CaseIterable {
    case before_treatment, week_4, week_8, week_12
    var label: String {
        switch self {
        case .before_treatment: return "Trước điều trị"
        case .week_4: return "Tuần 4"
        case .week_8: return "Tuần 8"
        case .week_12: return "Tuần 12"
        }
    }
}

struct Patient: Equatable {
    var id: Int
    var code: String
    var fullName: String
    /// yyyy-MM-dd
    var dateOfBirth: String
    var gender: Gender
    var address: String
    var phone: String
    /// Number of distinct categories recorded at each time point (0...3), in TimePoint order.
    var recordCounts: [Int] = [0, 0, 0, 0]
}

struct PatientRecord {
    var id: Int
    var patientId: Int
    var category: PhotoCategory
    var timePoint: TimePoint
    /// Image path like `/public/patients/x.jpg`, or a number string for serum zinc.
    var data: String
    var note: String
    var createdAt: String
}
