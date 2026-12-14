enum RootSearchPhase: Equatable {
    case inactive
    case editing
    case results
    case restoringQuery
}

enum RootSearchEvent: Equatable {
    case presentationChanged(Bool)
    case submitted
    case queryCleared
    case queryRestored
}

struct RootSearchState: Equatable {
    let collapseOnSubmit: Bool
    private(set) var phase: RootSearchPhase = .inactive

    init(collapseOnSubmit: Bool = false) {
        self.collapseOnSubmit = collapseOnSubmit
    }

    var isPresented: Bool {
        phase == .editing || phase == .results
    }

    mutating func send(_ event: RootSearchEvent) {
        switch event {
        case .presentationChanged(let presented):
            // SwiftUI echoes the requested dismissal after clearing the text.
            guard isPresented != presented else { return }
            phase = presented ? .editing : .inactive
        case .submitted:
            guard isPresented else { return }
            phase = collapseOnSubmit ? .restoringQuery : .results
        case .queryCleared:
            guard isPresented else { return }
            phase = .editing
        case .queryRestored:
            guard phase == .restoringQuery else { return }
            phase = .inactive
        }
    }
}
