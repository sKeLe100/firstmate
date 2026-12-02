import json, datetime, sys
now = datetime.datetime.now(datetime.timezone.utc)
def iso(**kw): return (now + datetime.timedelta(**kw)).strftime('%Y-%m-%dT%H:%M:%S.000Z')
def w(id,label,kind,rem,**kw):
    d = {"id":id,"label":label,"kind":kind,"percentRemaining":rem,"windowSeconds":18000 if kind=="session" else 604800}
    d.update({k:v for k,v in kw.items()})
    return d
def write(path, providers):
    json.dump({"schemaVersion":1,"providers":providers}, open('fix/'+path,'w'), indent=1)

# 1. two agy pools: gemini healthy & behind, claude_gpt weekly ahead
write('pools.json', [{"provider":"agy","label":"Antigravity","source":"cli",
  "state":{"status":"fresh","refreshedAt":iso(seconds=-30),"sourcesTried":["cli"]},
  "windows":[
    w("gemini_5h","Gemini 5-hour","session",95,resetsAt=iso(hours=4,minutes=30)),
    w("gemini_weekly","Gemini weekly","weekly",95,resetsAt=iso(days=6)),
    w("claude_gpt_5h","Claude/GPT 5-hour","session",100,resetsAt=iso(hours=2,minutes=30)),
    w("claude_gpt_weekly","Claude/GPT weekly","weekly",84,resetsAt=iso(days=6)),
  ]}])

# 2. separate Gemini Argon pool burning ahead, gemini pool healthy
write('argon.json', [{"provider":"agy","label":"Antigravity","source":"cli",
  "state":{"status":"fresh","refreshedAt":iso(seconds=-30),"sourcesTried":["cli"]},
  "windows":[
    w("gemini_5h","Gemini 5-hour","session",95,resetsAt=iso(hours=4,minutes=30)),
    w("gemini_weekly","Gemini weekly","weekly",95,resetsAt=iso(days=6)),
    w("gemini_argon_5h","Gemini Argon 5-hour","session",100,resetsAt=iso(hours=4,minutes=30)),
    w("gemini_argon_weekly","Gemini Argon weekly","weekly",5,resetsAt=iso(days=6)),
  ]}])

# 3. gemini pool exhausted, claude_gpt healthy and behind
write('gemini-exhausted.json', [{"provider":"agy","label":"Antigravity","source":"cli",
  "state":{"status":"fresh","refreshedAt":iso(seconds=-30),"sourcesTried":["cli"]},
  "windows":[
    w("gemini_5h","Gemini 5-hour","session",0,resetsAt=iso(minutes=2)),
    w("gemini_weekly","Gemini weekly","weekly",100,resetsAt=iso(days=6,hours=22)),
    w("claude_gpt_5h","Claude/GPT 5-hour","session",100,resetsAt=iso(hours=2,minutes=30)),
    w("claude_gpt_weekly","Claude/GPT weekly","weekly",95,resetsAt=iso(days=6)),
  ]}])

# 4. a claude lane whose five-hour window is ahead of pace
write('claude-pace.json', [{"provider":"claude","label":"Claude","source":"cli",
  "state":{"status":"fresh","refreshedAt":iso(seconds=-30),"sourcesTried":["cli"]},
  "windows":[
    w("five_hour","5-hour","session",70,resetsAt=iso(hours=4,minutes=30)),
    w("seven_day","Weekly","weekly",90,resetsAt=iso(days=6)),
  ]}])
