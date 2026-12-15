from pathlib import Path
import sys
s=Path(sys.argv[1]).read_text(errors='replace')
for line in s.splitlines():
 if any(mark in line for mark in ['KEYBOARD_', 'CompanionContentPreviews:', 'CompanionConversationPendingDecisions:', 'CompanionConversationView:', 'Test Case ', ': error:']):
  print(line)
