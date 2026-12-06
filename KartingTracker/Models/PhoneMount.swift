//
//  PhoneMount.swift
//  KartingTracker
//
//  Where the phone was carried during a session. It changes how the motion
//  sensors are read: on the steering wheel the phone also turns with the wheel,
//  which gives the steering angle but has to be taken out of the kart's turning.
//

import Foundation

enum PhoneMount: String, CaseIterable, Codable {
    case pocket, steeringWheel, kart

    var title: String {
        switch self {
        case .pocket: "Pocket"
        case .steeringWheel: "Steering wheel"
        case .kart: "Kart body"
        }
    }

    var systemImage: String {
        switch self {
        case .pocket: "figure.seated.side"
        case .steeringWheel: "steeringwheel"
        case .kart: "car.side"
        }
    }

    var hint: String {
        switch self {
        case .pocket: "In a pocket or chest harness. GPS is weaker: your body blocks part of the sky."
        case .steeringWheel: "Held firmly in the middle of the wheel, screen toward you. Also records your steering. Use a mount with a vibration damper."
        case .kart: "Fixed to the fairing or frame. Best GPS, nothing moves the phone."
        }
    }
}
