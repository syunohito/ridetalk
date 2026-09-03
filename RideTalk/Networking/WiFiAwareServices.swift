import WiFiAware

let rideTalkServiceName = "_ridetalk-audio._udp"

extension WAPublishableService {
    static var rideTalkAudio: WAPublishableService {
        guard let service = allServices[rideTalkServiceName] else {
            preconditionFailure("Info.plist is missing the \(rideTalkServiceName) publishable service")
        }
        return service
    }
}

extension WASubscribableService {
    static var rideTalkAudio: WASubscribableService {
        guard let service = allServices[rideTalkServiceName] else {
            preconditionFailure("Info.plist is missing the \(rideTalkServiceName) subscribable service")
        }
        return service
    }
}
