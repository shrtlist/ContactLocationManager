//
//  ChangeHistoryTokenError.swift
//  ContactLocationManager
//

@preconcurrency import Contacts

func isUnusableChangeHistoryToken(_ error: any Error) -> Bool {
    switch (error as? CNError)?.code {
    case .changeHistoryExpired, .changeHistoryInvalidAnchor: true
    default: false
    }
}
