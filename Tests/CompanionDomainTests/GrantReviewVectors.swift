// Written from the desktop's own approval-routing.ts and canonical.ts, with Node's SHA-256; `desktop …` rows are its
// test/fixtures/annex-mobile/reviewed-grant-answers.json, whole, at d2a0398912. Don't edit a value by hand.
enum GrantReviewVectors {
    static let json = ###"""
{
 "vectors": [
  {
   "name": "agentReview",
   "request": {
    "requestId": "gr_agent",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "create_managed_agent",
    "arguments": "{\n  \"a\": \"/x\"\n}",
    "answers": [
     "allow_once",
     "decline"
    ],
    "agentReview": {
     "importId": "i1",
     "projectId": "p",
     "projectPath": "/projects/d\u00e9mo/a\"b\\c",
     "name": "Builder \ud83d\ude00",
     "templateId": "t",
     "templateName": "Reviewer",
     "settings": {
      "orchestrator": "claude-code",
      "model": "default",
      "effort": null,
      "access": "ask",
      "freeAgentMode": false,
      "idleSleep": 30,
      "ratio": 0.1,
      "orchestration": {
       "orchestrate": true,
       "connectToDispatcher": false,
       "maxHelpers": 4
      }
     },
     "setup": {
      "blocks": [
       "b2",
       "b1"
      ],
      "skills": [],
      "mcps": []
     },
     "connectToDispatcher": true,
     "effects": [
      "Line one\nline\ttwo \u0001\u007f\u2028",
      "https://example.com/a/b"
     ]
    },
    "details": "Create Builder.\n\n{\"a\": 1}"
   },
   "required": true,
   "digest": "e56c80735b929858a5e3a83f95fb7e7922a44ea794a3fe4c2995e7fa820ef32e"
  },
  {
   "name": "agentReviewNoText",
   "request": {
    "requestId": "gr_agent2",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "create_managed_agent",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "agentReview": {
     "importId": "i1",
     "projectId": "p",
     "projectPath": "/projects/d\u00e9mo/a\"b\\c",
     "name": "Builder \ud83d\ude00",
     "templateId": "t",
     "templateName": "Reviewer",
     "settings": {
      "orchestrator": "claude-code",
      "model": "default",
      "effort": null,
      "access": "ask",
      "freeAgentMode": false,
      "idleSleep": 30,
      "ratio": 0.1,
      "orchestration": {
       "orchestrate": true,
       "connectToDispatcher": false,
       "maxHelpers": 4
      }
     },
     "setup": {
      "blocks": [
       "b2",
       "b1"
      ],
      "skills": [],
      "mcps": []
     },
     "connectToDispatcher": true,
     "effects": [
      "Line one\nline\ttwo \u0001\u007f\u2028",
      "https://example.com/a/b"
     ]
    }
   },
   "required": true,
   "digest": "f5abc1273d15bfdfb7deab99724cbdbad2b54d7fae0b3faaf201b7ee4d863a01"
  },
  {
   "name": "agentReviewEmptyArguments",
   "request": {
    "requestId": "gr_agent3",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "create_managed_agent",
    "arguments": "",
    "answers": [
     "allow_once",
     "decline"
    ],
    "agentReview": {
     "importId": "i1",
     "projectId": "p",
     "projectPath": "/projects/d\u00e9mo/a\"b\\c",
     "name": "Builder \ud83d\ude00",
     "templateId": "t",
     "templateName": "Reviewer",
     "settings": {
      "orchestrator": "claude-code",
      "model": "default",
      "effort": null,
      "access": "ask",
      "freeAgentMode": false,
      "idleSleep": 30,
      "ratio": 0.1,
      "orchestration": {
       "orchestrate": true,
       "connectToDispatcher": false,
       "maxHelpers": 4
      }
     },
     "setup": {
      "blocks": [
       "b2",
       "b1"
      ],
      "skills": [],
      "mcps": []
     },
     "connectToDispatcher": true,
     "effects": [
      "Line one\nline\ttwo \u0001\u007f\u2028",
      "https://example.com/a/b"
     ]
    }
   },
   "required": true,
   "digest": "8c28b4d2a48d195ff9d535f52ca5458b51de9d7cb1bc75d9891504a29b45f977"
  },
  {
   "name": "importReview",
   "request": {
    "requestId": "gr_import",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "import_repository",
    "arguments": "{}",
    "answers": [
     "allow_once",
     "decline"
    ],
    "importReview": {
     "id": "plan",
     "agentId": "a",
     "url": "https://github.com/o/r",
     "defaultBranch": "main",
     "branch": "feature/x",
     "commit": "abc",
     "headCommit": "def",
     "destination": "/projects/new",
     "parent": "/projects",
     "parentIdentity": "1:2",
     "createdAt": 1798650217550,
     "expiresAt": 1798653817550.5,
     "effects": [
      "Clone"
     ]
    },
    "details": "Import"
   },
   "required": true,
   "digest": "551d41ca5d470bad3af966a26edbb8e7be8980b9186248e953e7dc30662e9427",
   "canonical": "{\"arguments\":\"{}\",\"details\":\"Import\",\"importReview\":{\"agentId\":\"a\",\"branch\":\"feature/x\",\"commit\":\"abc\",\"createdAt\":1798650217550,\"defaultBranch\":\"main\",\"destination\":\"/projects/new\",\"effects\":[\"Clone\"],\"expiresAt\":1798653817550.5,\"headCommit\":\"def\",\"id\":\"plan\",\"parent\":\"/projects\",\"parentIdentity\":\"1:2\",\"url\":\"https://github.com/o/r\"},\"requestId\":\"gr_import\"}"
  },
  {
   "name": "bothGroupB",
   "request": {
    "requestId": "gr_both",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "create_managed_agent",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "importReview": {
     "id": "plan",
     "agentId": "a",
     "url": "https://github.com/o/r",
     "defaultBranch": "main",
     "branch": "feature/x",
     "commit": "abc",
     "headCommit": "def",
     "destination": "/projects/new",
     "parent": "/projects",
     "parentIdentity": "1:2",
     "createdAt": 1798650217550,
     "expiresAt": 1798653817550.5,
     "effects": [
      "Clone"
     ]
    },
    "agentReview": {
     "importId": "i1",
     "projectId": "p",
     "projectPath": "/projects/d\u00e9mo/a\"b\\c",
     "name": "Builder \ud83d\ude00",
     "templateId": "t",
     "templateName": "Reviewer",
     "settings": {
      "orchestrator": "claude-code",
      "model": "default",
      "effort": null,
      "access": "ask",
      "freeAgentMode": false,
      "idleSleep": 30,
      "ratio": 0.1,
      "orchestration": {
       "orchestrate": true,
       "connectToDispatcher": false,
       "maxHelpers": 4
      }
     },
     "setup": {
      "blocks": [
       "b2",
       "b1"
      ],
      "skills": [],
      "mcps": []
     },
     "connectToDispatcher": true,
     "effects": [
      "Line one\nline\ttwo \u0001\u007f\u2028",
      "https://example.com/a/b"
     ]
    }
   },
   "required": true,
   "digest": "a005cb5ef51582dd974bd81e6ff1542982ab532786ce18e4e45d2d9f545cc667"
  },
  {
   "name": "deleteMode",
   "request": {
    "requestId": "gr_del",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "delete_agents",
    "arguments": "ignored",
    "answers": [
     "allow_once",
     "decline"
    ],
    "deleteReview": {
     "items": [
      {
       "index": 0,
       "requestedProject": "Demo",
       "requestedAgent": "w",
       "status": "ready",
       "worktree": "delete",
       "helpers": "keep",
       "force": false,
       "helperTargets": [],
       "mode": "delete"
      },
      {
       "index": 1,
       "requestedProject": "Demo",
       "requestedAgent": "w",
       "status": "ready",
       "worktree": "keep",
       "helpers": "keep",
       "force": false,
       "helperTargets": []
      }
     ]
    },
    "details": "ignored"
   },
   "required": true,
   "digest": "138e76d89b3715418194dbf02edc9991f0a3956db0406044e9e46304a5491324",
   "canonical": "{\"deleteReview\":{\"items\":[{\"force\":false,\"helperTargets\":[],\"helpers\":\"keep\",\"index\":0,\"requestedAgent\":\"w\",\"requestedProject\":\"Demo\",\"status\":\"ready\",\"worktree\":\"delete\"},{\"force\":false,\"helperTargets\":[],\"helpers\":\"keep\",\"index\":1,\"requestedAgent\":\"w\",\"requestedProject\":\"Demo\",\"status\":\"ready\",\"worktree\":\"keep\"}]},\"requestId\":\"gr_del\"}"
  },
  {
   "name": "deleteSavePatch",
   "request": {
    "requestId": "gr_patch",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "agent.deleteWithPatch",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "deleteReview": {
     "items": [
      {
       "index": 0,
       "requestedProject": "Demo",
       "requestedAgent": "w",
       "status": "ready",
       "worktree": "delete",
       "helpers": "keep",
       "force": false,
       "helperTargets": [],
       "mode": "save-patch"
      }
     ]
    }
   },
   "required": true,
   "digest": "f5186e1e324268694e42a1779e94175fa69205c35a887ce3928d3c6d216f5e9a",
   "canonical": "{\"deleteReview\":{\"items\":[{\"force\":false,\"helperTargets\":[],\"helpers\":\"keep\",\"index\":0,\"mode\":\"save-patch\",\"requestedAgent\":\"w\",\"requestedProject\":\"Demo\",\"status\":\"ready\",\"worktree\":\"delete\"}]},\"requestId\":\"gr_patch\"}"
  },
  {
   "name": "deleteSavePatchWrongTool",
   "request": {
    "requestId": "gr_bad1",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "delete_agents",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "deleteReview": {
     "items": [
      {
       "index": 0,
       "requestedProject": "Demo",
       "requestedAgent": "w",
       "status": "ready",
       "worktree": "delete",
       "helpers": "keep",
       "force": false,
       "helperTargets": [],
       "mode": "save-patch"
      }
     ]
    }
   },
   "required": true,
   "digest": null
  },
  {
   "name": "deleteModeKeep",
   "request": {
    "requestId": "gr_bad2",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "create_managed_agent",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "deleteReview": {
     "items": [
      {
       "index": 0,
       "requestedProject": "Demo",
       "requestedAgent": "w",
       "status": "ready",
       "worktree": "keep",
       "helpers": "keep",
       "force": false,
       "helperTargets": [],
       "mode": "delete"
      }
     ]
    }
   },
   "required": true,
   "digest": null
  },
  {
   "name": "deleteNullMode",
   "request": {
    "requestId": "gr_bad3",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "create_managed_agent",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "deleteReview": {
     "items": [
      {
       "index": 0,
       "requestedProject": "Demo",
       "requestedAgent": "w",
       "status": "ready",
       "worktree": "delete",
       "helpers": "keep",
       "force": false,
       "helperTargets": [],
       "mode": null
      }
     ]
    }
   },
   "required": true,
   "digest": null
  },
  {
   "name": "deleteNoItems",
   "request": {
    "requestId": "gr_bad4",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "create_managed_agent",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "deleteReview": {}
   },
   "required": true,
   "digest": null
  },
  {
   "name": "remoteCreate",
   "request": {
    "requestId": "gr_remote",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "remote_create_group_project",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "remoteCreateReview": {
     "machine": "d",
     "machineName": "Desk",
     "name": "Team",
     "scopeLabel": "the whole app",
     "membershipLabel": "all agents",
     "excluded": [
      "b",
      "a"
     ]
    }
   },
   "required": true,
   "digest": "5345420ab17c913a5ea00dbaa4ba762dba9e87b734e777c8258cef4808996924",
   "canonical": "{\"remoteCreateReview\":{\"excluded\":[\"b\",\"a\"],\"machine\":\"d\",\"machineName\":\"Desk\",\"membershipLabel\":\"all agents\",\"name\":\"Team\",\"scopeLabel\":\"the whole app\"},\"requestId\":\"gr_remote\"}"
  },
  {
   "name": "browser",
   "request": {
    "requestId": "gr_browser",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "browser_evaluate",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "browserEvaluateReview": {
     "agentId": "a",
     "widgetId": "w",
     "webContentsId": 7,
     "url": "https://example.com/?q=1&x=</script>",
     "uniqueContextId": "-1.2",
     "expression": "fetch(\"/a\")\r\n\b\f// \u2713"
    }
   },
   "required": true,
   "digest": "4d6a90b54cda94a70a72f9a09a2624f55986e31933c7db26805831716b799cbf",
   "canonical": "{\"browserEvaluateReview\":{\"agentId\":\"a\",\"expression\":\"fetch(\\\"/a\\\")\\r\\n\\b\\f// \u2713\",\"uniqueContextId\":\"-1.2\",\"url\":\"https://example.com/?q=1&x=</script>\",\"webContentsId\":7,\"widgetId\":\"w\"},\"requestId\":\"gr_browser\"}"
  },
  {
   "name": "grantChange",
   "request": {
    "requestId": "gr_change",
    "kind": "grant",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": null,
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "grantChangeReview": {
     "action": "agent.wake",
     "actionLabel": "Wake",
     "target": {
      "kind": "app"
     },
     "targetLabel": "the app",
     "beforeMode": "off",
     "afterMode": "allow",
     "direction": "raise",
     "widerAskLabel": "All agents",
     "triggeredByRemote": true
    }
   },
   "required": true,
   "digest": "ef76e2050bd646ad2d4735f0d6a89ace64b23454e1f9f797a4688173ebc20d17",
   "canonical": "{\"grantChangeReview\":{\"action\":\"agent.wake\",\"actionLabel\":\"Wake\",\"afterMode\":\"allow\",\"beforeMode\":\"off\",\"direction\":\"raise\",\"target\":{\"kind\":\"app\"},\"targetLabel\":\"the app\",\"triggeredByRemote\":true,\"widerAskLabel\":\"All agents\"},\"requestId\":\"gr_change\"}"
  },
  {
   "name": "unavailable",
   "request": {
    "requestId": "gr_un",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "agent.create"
    ],
    "toolName": "create_managed_agent",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "reviewUnavailable": true,
    "agentReview": {
     "importId": "i1",
     "projectId": "p",
     "projectPath": "/projects/d\u00e9mo/a\"b\\c",
     "name": "Builder \ud83d\ude00",
     "templateId": "t",
     "templateName": "Reviewer",
     "settings": {
      "orchestrator": "claude-code",
      "model": "default",
      "effort": null,
      "access": "ask",
      "freeAgentMode": false,
      "idleSleep": 30,
      "ratio": 0.1,
      "orchestration": {
       "orchestrate": true,
       "connectToDispatcher": false,
       "maxHelpers": 4
      }
     },
     "setup": {
      "blocks": [
       "b2",
       "b1"
      ],
      "skills": [],
      "mcps": []
     },
     "connectToDispatcher": true,
     "effects": [
      "Line one\nline\ttwo \u0001\u007f\u2028",
      "https://example.com/a/b"
     ]
    }
   },
   "required": true,
   "digest": null
  },
  {
   "name": "fileOffer",
   "request": {
    "requestId": "gr_file",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [],
    "toolName": "file_offer.receive",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ],
    "fileOfferReview": {
     "offerId": "o",
     "machine": "m",
     "machineName": "Desk",
     "sender": {
      "actor": "agent",
      "name": "River"
     },
     "file": {
      "name": "a.txt",
      "size": 5,
      "reportedType": "text/plain"
     },
     "offerExpiresAt": "x"
    }
   },
   "required": false,
   "digest": null
  },
  {
   "name": "plain",
   "request": {
    "requestId": "gr_plain",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.read"
    ],
    "toolName": "list_connections",
    "arguments": "{}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionLocal",
   "request": {
    "requestId": "gr_conn",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"to\":\"B/\u2603\",\"from\":\"A\",\"two_way\":true,\"allow_back\":[\"wake_agent\",\"send_message\"],\"allow\":[\"send_message\",\"get_status\"],\"n\":9007199254740993,\"f\":1e+21}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": "6f68dec29a6b40759d7b3832b44b9bf64eb73e30245640785e458d597f781a9f",
   "canonical": "{\"actions\":[\"agent.read\",\"connection.manage\"],\"args\":{\"allow\":[\"send_message\",\"get_status\"],\"allow_back\":[\"wake_agent\",\"send_message\"],\"f\":1e+21,\"from\":\"A\",\"n\":9007199254740992,\"to\":\"B/\u2603\",\"two_way\":true},\"tool\":\"connect_agents\"}"
  },
  {
   "name": "connectionRelayed",
   "request": {
    "requestId": "relay_1",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"to\":\"B/\u2603\",\"from\":\"A\",\"two_way\":true,\"allow_back\":[\"wake_agent\",\"send_message\"],\"allow\":[\"send_message\",\"get_status\"],\"n\":9007199254740993,\"f\":1e+21}",
    "answers": [
     "allow_once",
     "decline"
    ],
    "origin": {
     "machine": "m",
     "name": "Desk",
     "requestId": "gr_conn"
    }
   },
   "required": true,
   "digest": "6f68dec29a6b40759d7b3832b44b9bf64eb73e30245640785e458d597f781a9f",
   "canonical": "{\"actions\":[\"agent.read\",\"connection.manage\"],\"args\":{\"allow\":[\"send_message\",\"get_status\"],\"allow_back\":[\"wake_agent\",\"send_message\"],\"f\":1e+21,\"from\":\"A\",\"n\":9007199254740992,\"to\":\"B/\u2603\",\"two_way\":true},\"tool\":\"connect_agents\"}"
  },
  {
   "name": "connectionBothAliases",
   "request": {
    "requestId": "c1",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"A\",\"to\":\"B\",\"twoWay\":false,\"two_way\":false}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": "6460091183e22fe88cf22bc1bea93c52afd3d78c3efb7b53204f3222c4b23f94",
   "canonical": "{\"actions\":[\"agent.read\",\"connection.manage\"],\"args\":{\"from\":\"A\",\"to\":\"B\",\"twoWay\":false,\"two_way\":false},\"tool\":\"connect_agents\"}"
  },
  {
   "name": "connectionAliasConflict",
   "request": {
    "requestId": "c2",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"A\",\"to\":\"B\",\"twoWay\":false,\"two_way\":true}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionNullAlias",
   "request": {
    "requestId": "c3",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"A\",\"to\":\"B\",\"twoWay\":null}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionUnknownTool",
   "request": {
    "requestId": "c4",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"A\",\"to\":\"B\",\"allow\":[\"rm\"]}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionNullAllow",
   "request": {
    "requestId": "c5",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"A\",\"to\":\"B\",\"allow\":null}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionTooManyTools",
   "request": {
    "requestId": "c6",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"A\",\"to\":\"B\",\"allow\":[\"get_status\",\"get_status\",\"get_status\",\"get_status\",\"get_status\",\"get_status\",\"get_status\",\"get_status\",\"get_status\"]}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionBlankEnd",
   "request": {
    "requestId": "c7",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\" \u00a0\ufeff\u2028\",\"to\":\"B\"}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionControlEnd",
   "request": {
    "requestId": "c8",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"A\u007f\",\"to\":\"B\"}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionLongEnd",
   "request": {
    "requestId": "c9",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\",\"to\":\"B\"}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionMaxEnd",
   "request": {
    "requestId": "c10",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":\"\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\ud83d\ude00\",\"to\":\"B\"}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": "aa0ceefa602e75c54bc2f111d6d1b99f43d3c7dd081d801072a52ea84a05d071"
  },
  {
   "name": "connectionInvalidJSON",
   "request": {
    "requestId": "c12",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "{\"from\":",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionList",
   "request": {
    "requestId": "c13",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": "[]",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "connectionAbsent",
   "request": {
    "requestId": "c14",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "connect_agents",
    "arguments": null,
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "setToolsNoAllow",
   "request": {
    "requestId": "c15",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "set_connection_tools",
    "arguments": "{\"from\":\"A\",\"to\":\"B\"}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": null
  },
  {
   "name": "setTools",
   "request": {
    "requestId": "c16",
    "kind": "call",
    "projectId": "demo",
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "actions": [
     "connection.manage",
     "agent.read"
    ],
    "toolName": "set_connection_tools",
    "arguments": "{\"from\":\"A\",\"to\":\"B\",\"allow\":[]}",
    "answers": [
     "allow_once",
     "decline"
    ]
   },
   "required": false,
   "digest": "5238ec42642c1714ba031e207510b5ded653137ccdce2fe3b564049078889369",
   "canonical": "{\"actions\":[\"agent.read\",\"connection.manage\"],\"args\":{\"allow\":[],\"from\":\"A\",\"to\":\"B\"},\"tool\":\"set_connection_tools\"}"
  },
  {
   "name": "desktop gr_deleteReview",
   "request": {
    "actionLabels": [
     "Delete agents"
    ],
    "actions": [
     "agent.dispose"
    ],
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "allowEffect": "Allow this request once.",
    "answers": [
     "allow_once",
     "decline"
    ],
    "arguments": null,
    "deleteReview": {
     "items": [
      {
       "force": false,
       "helperTargets": [],
       "helpers": "keep",
       "index": 0,
       "requestedAgent": "Helper",
       "requestedProject": "Demo",
       "status": "ready",
       "target": {
        "agentId": "helper",
        "branch": "helper/standby",
        "name": "Helper",
        "project": "/projects/demo",
        "work": {
         "branch": "helper/standby",
         "hasRemote": false,
         "isValid": true,
         "uncommittedFiles": [],
         "unpushedCommits": []
        },
        "worktreePath": "/projects/demo/.clubhouse/agents/helper"
       },
       "worktree": "delete"
      }
     ]
    },
    "detail": null,
    "expiresAt": "2026-12-01T12:00:00.000Z",
    "kind": "call",
    "projectId": "demo",
    "reason": null,
    "requestId": "gr_deleteReview",
    "requestedAt": "2026-11-30T12:00:00.000Z",
    "summary": "Review this request",
    "target": null,
    "toolName": "delete_agents",
    "where": "Demo"
   },
   "required": true,
   "digest": "95047c9f46ace442311da77385e56c33f65f08141d805e25cb449c415bccbe61",
   "canonical": "{\"deleteReview\":{\"items\":[{\"force\":false,\"helperTargets\":[],\"helpers\":\"keep\",\"index\":0,\"requestedAgent\":\"Helper\",\"requestedProject\":\"Demo\",\"status\":\"ready\",\"target\":{\"agentId\":\"helper\",\"branch\":\"helper/standby\",\"name\":\"Helper\",\"project\":\"/projects/demo\",\"work\":{\"branch\":\"helper/standby\",\"hasRemote\":false,\"isValid\":true,\"uncommittedFiles\":[],\"unpushedCommits\":[]},\"worktreePath\":\"/projects/demo/.clubhouse/agents/helper\"},\"worktree\":\"delete\"}]},\"requestId\":\"gr_deleteReview\"}"
  },
  {
   "name": "desktop gr_remoteCreateReview",
   "request": {
    "actionLabels": [
     "Make and remove connections"
    ],
    "actions": [
     "connection.manage"
    ],
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "allowEffect": "Allow this request once.",
    "answers": [
     "allow_once",
     "decline"
    ],
    "arguments": "{\"machine\":\"desktop-a\",\"requestId\":\"rc_example\"}",
    "detail": null,
    "expiresAt": "2026-12-01T12:00:00.000Z",
    "kind": "call",
    "projectId": "demo",
    "reason": null,
    "remoteCreateReview": {
     "excluded": [],
     "machine": "desktop-a",
     "machineName": "Desk",
     "membershipLabel": "all agents",
     "name": "Demo team",
     "scopeLabel": "the whole app"
    },
    "requestId": "gr_remoteCreateReview",
    "requestedAt": "2026-11-30T12:00:00.000Z",
    "summary": "Review this request",
    "target": null,
    "toolName": "remote_create_group_project",
    "where": "Demo"
   },
   "required": true,
   "digest": "c3369d63a4d5b3a87db187183433a972f290109a7176f326fc920d7fbfc5d1f4",
   "canonical": "{\"remoteCreateReview\":{\"excluded\":[],\"machine\":\"desktop-a\",\"machineName\":\"Desk\",\"membershipLabel\":\"all agents\",\"name\":\"Demo team\",\"scopeLabel\":\"the whole app\"},\"requestId\":\"gr_remoteCreateReview\"}"
  },
  {
   "name": "desktop review_save_patch",
   "request": {
    "actions": [
     "agent.dispose"
    ],
    "answers": [
     "allow_once",
     "decline"
    ],
    "deleteReview": {
     "items": [
      {
       "force": false,
       "helperTargets": [],
       "helpers": "keep",
       "index": 0,
       "mode": "save-patch",
       "requestedAgent": "worker",
       "requestedProject": "Demo",
       "status": "ready",
       "worktree": "delete"
      }
     ]
    },
    "kind": "call",
    "requestId": "review_save_patch",
    "toolName": "agent.deleteWithPatch"
   },
   "required": true,
   "digest": "12d179c8f689096bb6ba24327f051e7b0c86bf8f89f652487794145a96c1fa67",
   "canonical": "{\"deleteReview\":{\"items\":[{\"force\":false,\"helperTargets\":[],\"helpers\":\"keep\",\"index\":0,\"mode\":\"save-patch\",\"requestedAgent\":\"worker\",\"requestedProject\":\"Demo\",\"status\":\"ready\",\"worktree\":\"delete\"}]},\"requestId\":\"review_save_patch\"}"
  },
  {
   "name": "desktop review_connection_read",
   "request": {
    "actionLabels": [
     "View connections"
    ],
    "actions": [
     "connection.read"
    ],
    "agent": {
     "agentId": "viewer",
     "name": "Viewer"
    },
    "allowEffect": "Allow runs this one call when it tries again. Its permissions stay as they are.",
    "answers": [
     "allow_once",
     "decline"
    ],
    "arguments": "{}",
    "detail": null,
    "expiresAt": "2027-01-16T08:00:00.000Z",
    "kind": "call",
    "projectId": "demo",
    "reason": null,
    "requestId": "review_connection_read",
    "requestedAt": "2027-01-15T08:00:00.000Z",
    "summary": "Wants to run list_connections, which needs: View connections on yourself.",
    "target": null,
    "toolName": "list_connections",
    "where": "yourself"
   },
   "required": false,
   "digest": null
  },
  {
   "name": "desktop grant_browser_evaluate",
   "request": {
    "actionLabels": [
     "Use canvas browsers"
    ],
    "actions": [
     "browser.act"
    ],
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "allowEffect": "Allow runs this waiting expression once on the reviewed page. This request expires after one minute; permissions stay as they are.",
    "answers": [
     "allow_once",
     "decline"
    ],
    "arguments": null,
    "browserEvaluateReview": {
     "agentId": "dispatcher",
     "expression": "fetch(\"/api/items\")\n\t.then((r) => r.json()) // \\ caf\u00e9 \u65e5\u672c \ud83d\ude00",
     "uniqueContextId": "context-1",
     "url": "https://example.com/a/b?q=1",
     "webContentsId": 42,
     "widgetId": "browser_1"
    },
    "detail": "This code runs in the page context and can access cookies, localStorage, and make network requests. Only allow if you trust this agent and the complete expression.",
    "expiresAt": "2026-12-31T12:00:00.000Z",
    "kind": "call",
    "projectId": "demo",
    "reason": null,
    "requestId": "grant_browser_evaluate",
    "requestedAt": "2026-12-30T12:00:00.000Z",
    "summary": "Wants to evaluate JavaScript in browser widget \"browser_1\".",
    "target": null,
    "toolName": "browser.evaluate",
    "where": "browser widget browser_1"
   },
   "required": true,
   "digest": "0602d679de3aa920e07bd19220c193a6e3be4e478cedf50b086745a1b8284f21",
   "canonical": "{\"browserEvaluateReview\":{\"agentId\":\"dispatcher\",\"expression\":\"fetch(\\\"/api/items\\\")\\n\\t.then((r) => r.json()) // \\\\ caf\u00e9 \u65e5\u672c \ud83d\ude00\",\"uniqueContextId\":\"context-1\",\"url\":\"https://example.com/a/b?q=1\",\"webContentsId\":42,\"widgetId\":\"browser_1\"},\"requestId\":\"grant_browser_evaluate\"}"
  },
  {
   "name": "desktop grant_permission_change",
   "request": {
    "actionLabels": [
     "Change app settings"
    ],
    "actions": [
     "settings.app.write"
    ],
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "allowEffect": "Allow changes this permission from Off to Ask first, where you can review or undo it later. Requested during a remote or federated turn.",
    "answers": [
     "allow_lasting",
     "decline"
    ],
    "arguments": null,
    "detail": null,
    "expiresAt": "2026-12-31T12:00:00.000Z",
    "grantChangeReview": {
     "action": "settings.app.write",
     "actionLabel": "Change app settings",
     "afterMode": "ask",
     "beforeMode": "off",
     "direction": "raise",
     "target": {
      "kind": "app"
     },
     "targetLabel": "the app",
     "triggeredByRemote": true
    },
    "kind": "grant",
    "projectId": "demo",
    "reason": "To set the cheap model for easy tasks.",
    "requestId": "grant_permission_change",
    "requestedAt": "2026-12-30T12:00:00.000Z",
    "summary": "Asks to change Change app settings on the app: Off \u2192 Ask first.",
    "target": {
     "kind": "app"
    },
    "toolName": null,
    "where": "the app"
   },
   "required": true,
   "digest": "d3a81595db7f30d2bfc24733dc1b51fe3cca5ea1041eb2eaffdf70856603d98b",
   "canonical": "{\"grantChangeReview\":{\"action\":\"settings.app.write\",\"actionLabel\":\"Change app settings\",\"afterMode\":\"ask\",\"beforeMode\":\"off\",\"direction\":\"raise\",\"target\":{\"kind\":\"app\"},\"targetLabel\":\"the app\",\"triggeredByRemote\":true},\"requestId\":\"grant_permission_change\"}"
  },
  {
   "name": "desktop grant_import",
   "request": {
    "actionLabels": [
     "Add or open projects"
    ],
    "actions": [
     "project.add"
    ],
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "allowEffect": "Allow runs this one call when it tries again. Its permissions stay as they are.",
    "answers": [
     "allow_once",
     "decline"
    ],
    "arguments": "{\n  \"importId\": \"import_1\",\n  \"destination\": \"/projects/app\"\n}",
    "detail": null,
    "details": "{\n  \"importId\": \"import_1\",\n  \"destination\": \"/projects/app\"\n}",
    "expiresAt": "2026-12-31T12:00:00.000Z",
    "importReview": {
     "agentId": "dispatcher",
     "branch": "release/2.0",
     "commit": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
     "createdAt": 1798632000000,
     "defaultBranch": "main",
     "destination": "/projects/app",
     "effects": [
      "Clone exactly this commit into /projects/app",
      "Add the project; create no agent"
     ],
     "expiresAt": 1798635600000,
     "headCommit": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
     "id": "import_1",
     "parent": "/projects",
     "parentIdentity": "16777232:42",
     "url": "https://github.com/example/app.git"
    },
    "kind": "call",
    "projectId": "demo",
    "reason": null,
    "requestId": "grant_import",
    "requestedAt": "2026-12-30T12:00:00.000Z",
    "summary": "Wants to run import_repository, which needs: Add or open projects on projects.",
    "target": null,
    "toolName": "import_repository",
    "where": "projects"
   },
   "required": true,
   "digest": "66fffb1ee6a1fa87313f30cba3276ea880be3a2def369f7c4c25c21abdee312f",
   "canonical": "{\"arguments\":\"{\\n  \\\"importId\\\": \\\"import_1\\\",\\n  \\\"destination\\\": \\\"/projects/app\\\"\\n}\",\"details\":\"{\\n  \\\"importId\\\": \\\"import_1\\\",\\n  \\\"destination\\\": \\\"/projects/app\\\"\\n}\",\"importReview\":{\"agentId\":\"dispatcher\",\"branch\":\"release/2.0\",\"commit\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"createdAt\":1798632000000,\"defaultBranch\":\"main\",\"destination\":\"/projects/app\",\"effects\":[\"Clone exactly this commit into /projects/app\",\"Add the project; create no agent\"],\"expiresAt\":1798635600000,\"headCommit\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"id\":\"import_1\",\"parent\":\"/projects\",\"parentIdentity\":\"16777232:42\",\"url\":\"https://github.com/example/app.git\"},\"requestId\":\"grant_import\"}"
  },
  {
   "name": "desktop grant_create_agent",
   "request": {
    "actionLabels": [
     "Create agents"
    ],
    "actions": [
     "agent.create"
    ],
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "agentReview": {
     "connectToDispatcher": true,
     "effects": [
      "Create one managed durable agent in its own new worktree.",
      "Leave the agent asleep. No prompt is sent."
     ],
     "importId": "import_1",
     "name": "docs-writer",
     "projectId": "project_app",
     "projectPath": "/projects/app",
     "settings": {
      "access": "ask",
      "effort": null,
      "freeAgentMode": false,
      "idleSleep": 30,
      "model": "default",
      "orchestration": {
       "connectToDispatcher": false,
       "maxHelpers": 2,
       "orchestrate": true
      },
      "orchestrator": "claude-code"
     },
     "setup": {
      "blocks": [
       "block_style",
       "block_base"
      ],
      "mcps": [
       "clubhouse"
      ],
      "skills": [
       "skill_docs"
      ]
     },
     "templateId": "template_docs",
     "templateName": "Docs writer"
    },
    "allowEffect": "Allow runs this one call when it tries again. Its permissions stay as they are.",
    "answers": [
     "allow_once",
     "decline"
    ],
    "arguments": "{\n  \"importId\": \"import_1\",\n  \"name\": \"docs-writer\",\n  \"templateId\": \"template_docs\",\n  \"connectToDispatcher\": true\n}",
    "detail": null,
    "details": "{\n  \"importId\": \"import_1\",\n  \"name\": \"docs-writer\",\n  \"templateId\": \"template_docs\",\n  \"connectToDispatcher\": true\n}",
    "expiresAt": "2026-12-31T12:00:00.000Z",
    "kind": "call",
    "projectId": "demo",
    "reason": null,
    "requestId": "grant_create_agent",
    "requestedAt": "2026-12-30T12:00:00.000Z",
    "summary": "Wants to run create_managed_agent, which needs: Create agents on projects.",
    "target": null,
    "toolName": "create_managed_agent",
    "where": "projects"
   },
   "required": true,
   "digest": "e3c78a6228f0d1767e15a18ad8daa9c202c1210e31631183c01673e25ab969da",
   "canonical": "{\"agentReview\":{\"connectToDispatcher\":true,\"effects\":[\"Create one managed durable agent in its own new worktree.\",\"Leave the agent asleep. No prompt is sent.\"],\"importId\":\"import_1\",\"name\":\"docs-writer\",\"projectId\":\"project_app\",\"projectPath\":\"/projects/app\",\"settings\":{\"access\":\"ask\",\"effort\":null,\"freeAgentMode\":false,\"idleSleep\":30,\"model\":\"default\",\"orchestration\":{\"connectToDispatcher\":false,\"maxHelpers\":2,\"orchestrate\":true},\"orchestrator\":\"claude-code\"},\"setup\":{\"blocks\":[\"block_style\",\"block_base\"],\"mcps\":[\"clubhouse\"],\"skills\":[\"skill_docs\"]},\"templateId\":\"template_docs\",\"templateName\":\"Docs writer\"},\"arguments\":\"{\\n  \\\"importId\\\": \\\"import_1\\\",\\n  \\\"name\\\": \\\"docs-writer\\\",\\n  \\\"templateId\\\": \\\"template_docs\\\",\\n  \\\"connectToDispatcher\\\": true\\n}\",\"details\":\"{\\n  \\\"importId\\\": \\\"import_1\\\",\\n  \\\"name\\\": \\\"docs-writer\\\",\\n  \\\"templateId\\\": \\\"template_docs\\\",\\n  \\\"connectToDispatcher\\\": true\\n}\",\"requestId\":\"grant_create_agent\"}"
  },
  {
   "name": "desktop relay_connect",
   "request": {
    "actionLabels": [
     "Make and remove connections"
    ],
    "actions": [
     "connection.manage"
    ],
    "agent": {
     "agentId": "dispatcher",
     "name": "Dispatcher"
    },
    "allowEffect": "Allow runs this one call when it tries again. Its permissions stay as they are.",
    "answers": [
     "allow_once",
     "decline"
    ],
    "arguments": "{\n  \"from\": \"planner\",\n  \"to\": \"docs/writer@desktop-b\",\n  \"twoWay\": true,\n  \"allow\": [\n    \"send_message\",\n    \"send_file\"\n  ],\n  \"allow_back\": [\n    \"get_status\"\n  ]\n}",
    "detail": null,
    "expiresAt": "2026-12-31T12:00:00.000Z",
    "kind": "call",
    "origin": {
     "machine": "desktop-b",
     "name": "Studio",
     "requestId": "grant_connect"
    },
    "projectId": "demo",
    "reason": null,
    "requestId": "relay_connect",
    "requestedAt": "2026-12-30T12:00:00.000Z",
    "summary": "Wants to run connect_agents, which needs: Make and remove connections on agents.",
    "target": null,
    "toolName": "connect_agents",
    "where": "agents"
   },
   "required": true,
   "digest": "e5e3e7681a331056ae68bdc4a4b69ff603aaecb2c71452161a11363793711441",
   "canonical": "{\"actions\":[\"connection.manage\"],\"args\":{\"allow\":[\"send_message\",\"send_file\"],\"allow_back\":[\"get_status\"],\"from\":\"planner\",\"to\":\"docs/writer@desktop-b\",\"twoWay\":true},\"tool\":\"connect_agents\"}"
  },
  {
   "name": "desktop grant_file_offer",
   "request": {
    "actionLabels": [],
    "actions": [],
    "agent": {
     "agentId": "__app__",
     "name": "Clubhouse"
    },
    "allowEffect": "Accept receives the file, checks it, and saves it on this computer: in a folder you choose here, or in Downloads when you accept from another device. Decline refuses it.",
    "answers": [
     "allow_once",
     "decline"
    ],
    "arguments": null,
    "detail": null,
    "expiresAt": "2026-12-31T12:00:00.000Z",
    "fileOfferReview": {
     "file": {
      "name": "report.pdf",
      "reportedType": "binary",
      "size": 2048
     },
     "machine": "desktop-a",
     "machineName": "Desk",
     "offerExpiresAt": "2026-12-31T12:00:00.000Z",
     "offerId": "offer_1",
     "sender": {
      "actor": "human",
      "name": "Desk"
     }
    },
    "kind": "call",
    "projectId": "__app__",
    "reason": null,
    "requestId": "grant_file_offer",
    "requestedAt": "2026-12-30T12:00:00.000Z",
    "summary": "Desk offers the file \"report.pdf\" (2 KB).",
    "target": null,
    "toolName": "file_offer.receive",
    "where": "this computer"
   },
   "required": false,
   "digest": null
  }
 ],
 "keys": {
  "text": "{\"helpers\":1,\"helperTargets\":2,\"10\":3,\"2\":4,\"\ufffd\":5,\"\ud83d\ude00\":6,\"\u00e9\":7,\"Z\":8,\"a/b\":9,\"\":10}",
  "canonical": "{\"\":10,\"10\":3,\"2\":4,\"Z\":8,\"a/b\":9,\"helperTargets\":2,\"helpers\":1,\"\u00e9\":7,\"\ud83d\ude00\":6,\"\ufffd\":5}"
 },
 "numbers": [
  [
   "0",
   "0"
  ],
  [
   "-0",
   "0"
  ],
  [
   "1.0",
   "1"
  ],
  [
   "-1.50",
   "-1.5"
  ],
  [
   "100000",
   "100000"
  ],
  [
   "1e5",
   "100000"
  ],
  [
   "123456789012345680000",
   "123456789012345680000"
  ],
  [
   "1e20",
   "100000000000000000000"
  ],
  [
   "1e21",
   "1e+21"
  ],
  [
   "1.5e21",
   "1.5e+21"
  ],
  [
   "1.2345e25",
   "1.2345e+25"
  ],
  [
   "0.1",
   "0.1"
  ],
  [
   "0.000001",
   "0.000001"
  ],
  [
   "0.0000001",
   "1e-7"
  ],
  [
   "1.5e-7",
   "1.5e-7"
  ],
  [
   "-1.25e-9",
   "-1.25e-9"
  ],
  [
   "5e-324",
   "5e-324"
  ],
  [
   "1.7976931348623157e308",
   "1.7976931348623157e+308"
  ],
  [
   "9007199254740993",
   "9007199254740992"
  ],
  [
   "9223372036854775807",
   "9223372036854776000"
  ],
  [
   "-9223372036854775808",
   "-9223372036854776000"
  ],
  [
   "12345678901234567890",
   "12345678901234567000"
  ],
  [
   "0.30000000000000004",
   "0.30000000000000004"
  ],
  [
   "333333333.33333329",
   "333333333.3333333"
  ],
  [
   "4.35",
   "4.35"
  ],
  [
   "1e-6",
   "0.000001"
  ],
  [
   "123.456",
   "123.456"
  ],
  [
   "1000000000000000128",
   "1000000000000000100"
  ],
  [
   "1.5515404877027217e-13",
   "1.5515404877027217e-13"
  ],
  [
   "1.324834826553629e+28",
   "1.324834826553629e+28"
  ],
  [
   "1794614795.0341063",
   "1794614795.0341063"
  ],
  [
   "-3.273019789845226e+21",
   "-3.273019789845226e+21"
  ],
  [
   "2072738412335859500",
   "2072738412335859500"
  ],
  [
   "2.3941934143166034e-11",
   "2.3941934143166034e-11"
  ],
  [
   "2.9389607943310227e-20",
   "2.9389607943310227e-20"
  ],
  [
   "7.987156537355466e-18",
   "7.987156537355466e-18"
  ],
  [
   "-29105159630582276",
   "-29105159630582276"
  ],
  [
   "37130641977829230000",
   "37130641977829230000"
  ],
  [
   "-0.0038866138453067345",
   "-0.0038866138453067345"
  ],
  [
   "2.313331368990863e-10",
   "2.313331368990863e-10"
  ],
  [
   "-2.206827400814196e-9",
   "-2.206827400814196e-9"
  ],
  [
   "4.1872441811427687e+21",
   "4.1872441811427687e+21"
  ],
  [
   "-8.073103408363231e-7",
   "-8.073103408363231e-7"
  ],
  [
   "3.197082284929735e-21",
   "3.197082284929735e-21"
  ],
  [
   "-3.4168872229833555e-12",
   "-3.4168872229833555e-12"
  ],
  [
   "-0.12302106601326773",
   "-0.12302106601326773"
  ],
  [
   "0.004729743008375979",
   "0.004729743008375979"
  ],
  [
   "2.535071376494631e-18",
   "2.535071376494631e-18"
  ],
  [
   "-639824567194946500000",
   "-639824567194946500000"
  ],
  [
   "3.1893670597064163e-13",
   "3.1893670597064163e-13"
  ],
  [
   "3579747701799385000",
   "3579747701799385000"
  ],
  [
   "2.0022141966047768e-25",
   "2.0022141966047768e-25"
  ],
  [
   "8.924713758251035e-27",
   "8.924713758251035e-27"
  ],
  [
   "1.909420791505566e-8",
   "1.909420791505566e-8"
  ],
  [
   "1.996604207435905e-16",
   "1.996604207435905e-16"
  ],
  [
   "-1.1772906762442042e-7",
   "-1.1772906762442042e-7"
  ],
  [
   "-8.18089244802524e+24",
   "-8.18089244802524e+24"
  ],
  [
   "-6.9471239843159555e-31",
   "-6.9471239843159555e-31"
  ],
  [
   "-2.4813542130782057e-24",
   "-2.4813542130782057e-24"
  ],
  [
   "1.668674054866971e-31",
   "1.668674054866971e-31"
  ],
  [
   "-2.13739368931269e-15",
   "-2.13739368931269e-15"
  ],
  [
   "-8.220386485671805e-19",
   "-8.220386485671805e-19"
  ],
  [
   "0.0030330565609191806",
   "0.0030330565609191806"
  ],
  [
   "3824126745492284400",
   "3824126745492284400"
  ],
  [
   "11331355600.306469",
   "11331355600.306469"
  ],
  [
   "-479.1938066385658",
   "-479.1938066385658"
  ],
  [
   "-0.051318287640492566",
   "-0.051318287640492566"
  ],
  [
   "1.636618378868615e-14",
   "1.636618378868615e-14"
  ],
  [
   "-1.1960148584079066e+25",
   "-1.1960148584079066e+25"
  ],
  [
   "-2.984601258293074",
   "-2.984601258293074"
  ],
  [
   "406261.68293238693",
   "406261.68293238693"
  ],
  [
   "-48581480.97925889",
   "-48581480.97925889"
  ],
  [
   "1.4892315894780826e-8",
   "1.4892315894780826e-8"
  ],
  [
   "30467534102.717197",
   "30467534102.717197"
  ],
  [
   "-21732211099812860",
   "-21732211099812860"
  ],
  [
   "0.04954063896999725",
   "0.04954063896999725"
  ],
  [
   "-3097.0263472278725",
   "-3097.0263472278725"
  ],
  [
   "173002839401831370000",
   "173002839401831370000"
  ],
  [
   "7223856475.7741375",
   "7223856475.7741375"
  ],
  [
   "-4.137719869212118e+25",
   "-4.137719869212118e+25"
  ],
  [
   "-4.125432967732396e-17",
   "-4.125432967732396e-17"
  ],
  [
   "-46775400427531144",
   "-46775400427531144"
  ],
  [
   "-190237045143841300000",
   "-190237045143841300000"
  ],
  [
   "-265275955090893400",
   "-265275955090893400"
  ],
  [
   "-9.102880935698228e-7",
   "-9.102880935698228e-7"
  ],
  [
   "-4.9105036258280754e-12",
   "-4.9105036258280754e-12"
  ],
  [
   "2083820107897660400",
   "2083820107897660400"
  ],
  [
   "2.942537073019211e+28",
   "2.942537073019211e+28"
  ]
 ]
}
"""###
}
