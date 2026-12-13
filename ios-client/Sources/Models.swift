import Foundation

struct Account: Codable, Identifiable, Equatable {
    var uid: String
    var name: String
    var school: String
    var cookie: String
    var server: String

    var id: String { uid }
    var display: String { name.isEmpty ? uid : name }
}

struct Lesson: Identifiable, Equatable {
    var id: String
    var title: String
    var classroomId: String = ""
}

struct Slide: Identifiable, Equatable, Codable {
    var id: String
    var cover: String
    var problem: Problem?
}

struct Presentation: Equatable, Codable {
    var id: String
    var title: String
    var slides: [Slide]
}

struct ProblemOption: Identifiable, Equatable, Codable {
    var label: String
    var text: String
    var id: String { label }
}

struct Problem: Identifiable, Equatable, Codable {
    var id: String
    var type: Int
    var body: String
    var options: [ProblemOption]
    var dt: Int64
    var cover: String

    var typeLabel: String {
        switch type {
        case 2: return "多选题"
        case 3: return "投票"
        case 4: return "填空题"
        case 5: return "主观题"
        default: return "单选题"
        }
    }
}

struct LessonEntry {
    var lessonId: String
    var lessonToken: String
    var bearer: String
    var activePresentationId: String = ""
    var presentation: Presentation?
}

struct AnswerResult {
    var code: Int
    var message: String
}

struct GeoState: Equatable {
    var active: Bool
    var centerLat: Double
    var centerLng: Double
    var radius: Int
    var endMs: Int64
    var message: String
}

struct GeoResponse {
    var status: Int
    var code: Int
    var message: String
}
