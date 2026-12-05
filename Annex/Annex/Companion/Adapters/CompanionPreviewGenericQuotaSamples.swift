import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

extension CompanionPreviewService {
    /// Normalized mobile QuotaView from Clubhouse#4637, not the raw `agy usage` probe reply.
    /// Sample data only: neither CLI has presets and no provider/account is contacted.
    static func genericQuotaPage() throws -> CompanionHelperRouting {
        try CompanionHelperRouting(json: JSONDecoder().decode(AnnexJSON.self, from: Data(genericQuotaSample.utf8)))
    }

    private static let genericQuotaSample = #"""
    {
      "revision": "generic-quota-sample",
      "labels": {"quota": {"known": "Limits available", "unknown": "Unknown"}, "unknown": {"not_read": "Not checked"}},
      "providers": {
        "antigravity-cli": {
          "autoEligible": false, "cells": {}, "quota": {
            "state": "known", "source": "cli_query", "asOf": "2027-01-15T08:00:00Z", "future": true,
            "buckets": [
              {"group": "Gemini Models", "bucket": "Gemini limit", "window": "weekly", "usedPercent": 4, "resetsAt": "2027-01-15T08:00:00Z"},
              {"group": "Gemini Models", "bucket": "Daily limit", "window": "daily", "usedPercent": 25, "resetsAt": null},
              {"group": "Gemini Models", "bucket": "Hourly limit", "window": "hourly", "usedPercent": null, "resetsAt": null},
              {"group": "Other Models", "bucket": "Other limit", "window": "rolling_moon", "usedPercent": 100, "resetsAt": "2027-01-15T09:00:00Z", "unknownField": 7}
            ]
          }
        },
        "future-cli": {"quota": {"state": "known", "buckets": [{"group": "Future group", "bucket": "Future limit", "window": "new_window", "usedPercent": 37.5, "resetsAt": null}]}},
        "unknown-cli": {"quota": null}
      }
    }
    """#
}
