#!/usr/bin/env python3
"""retime.py <Notes.json> <out.json> <HH:MM> : same notes, with the first message at that time today
and each later message a minute after, so a picture doesn't show when it happened to be staged."""
import json, sys, datetime
src, out, hhmm = sys.argv[1:4]
d = json.load(open(src))
h, m = map(int, hhmm.split(':'))
t = datetime.datetime.now().astimezone().replace(hour=h, minute=m, second=0, microsecond=0)
iso = lambda x: x.astimezone(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
for notes in d['apps'].values():
    for i, n in enumerate(notes):
        at = t + datetime.timedelta(minutes=2 * i)
        n['createdAt'] = iso(at)
        for k, r in enumerate(n.get('replies', []), start=1):
            r['createdAt'] = iso(at + datetime.timedelta(minutes=k))
        n['updatedAt'] = iso(at + datetime.timedelta(minutes=len(n.get('replies', []))))
json.dump(d, open(out, 'w'), indent=2)
for notes in d['apps'].values():
    for n in notes: print(n['id'], n['badgeNumber'], n['text'], '|', len(n.get('otherElements') or []) + 1, 'element(s) |', [r['text'] for r in n.get('replies', [])])
