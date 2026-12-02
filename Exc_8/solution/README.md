# Exercise 8: The crash report, live

## The example

The example waits only 5 s for late records and writes every interval once, in append mode. The on-call engineer is served with a p95 of 13.2 s, but the operations team is not, only 87.9 % of the rows are correct, 52 problems are missing and 25 have the wrong count.

The reason is the short watermark. 5 % of the records arrive up to 30 s late, but Spark closes an interval 5 s after its end and deletes its state, so every crash that arrives after that is lost. In the examples of the output, these crashes were 12 s and 27 s late.

All rows of one interval arrive together, because they are written in the same micro-batch, the first one after the watermark passed the end of the interval. That is why they come about 10 s after the interval ends, 5 s of watermark plus the time of a micro-batch or two.

## 1. My decision

I chose architecture B, alert early and correct later. My query waits 30 s for late records like A, but it uses output mode update instead of append. So an alert is sent as soon as a user has 3 crashes in an interval, and a new version is sent whenever the count changes. The pager keeps the first message of every key, and the operations team keeps the latest one.

```python
def start_query():
    records = read_stream().withWatermark("event_time", "30 seconds")   # keep each interval open 30 s for late records
    return write_alerts(crash_report(records), mode="update")           # alert at the 3rd crash, a new version when the count changes
```

A would not work for the on-call engineer, because in append mode every alert waits for the watermark, so it comes at least 30 s after the interval ends. C would also work, but it needs two systems and more code, and the alerts and the report can disagree. With B neither team has to wait for the other, the on-call engineer gets the alert early, and the operations team still gets the late records, because the state stays open for 30 s.

This has a cost. Every reader of crash_alerts must handle more than one message per key, either an update with a new count or a repeat after a restart. The count in a page is not always the final count, for example a page can say 3 crashes and the report later says 4, and the operations view is only final once the watermark has passed the interval. The topic also gets more messages than there are problems, 829 messages for 659 problems in my run, and Spark keeps the state for 30 s, so it keeps more state rows than the example. The alerts and the report cannot disagree about which problems exist, because both come from the same stream, only the count in a page can be lower than the final count.

## 2. My query in Spark

Spark runs the query in micro-batches. Each one reads the new records from Kafka, updates the counts and writes the rows that changed.

![alt text](ui-runs.png)

The list shows two runs of my query with the same ID, 7d3df880, but a different Run ID. The ID is stored in the checkpoint, so the second run is the same query that continued, only the Run ID is new for every start. The first run failed after batch 19, which is the simulated crash, and the second run went on until batch 58 instead of starting at 0 again. The example has another ID, cb777707, because check_all deletes the checkpoint before every check and so starts a new query.

The restart reused what was in the checkpoint, the Kafka offsets where the query stopped, the list of finished micro-batches, and the state with the open counts. Batch 19 was already written to Kafka but not yet noted in the checkpoint, so the new run did it again with the same offsets and the same state, and wrote the same alerts a second time.

The checkpoint behaves like architecture A of Exercise 7, a state file next to the output that is written after the output. A crash between the two means that the last micro-batch is written twice, so we get at least once, not exactly once. The readers then remove the repeats by key, which is like architecture C of Exercise 7.

![alt text](ui-delay.png)

A micro-batch takes about 2 s, between 1.5 and 3 s, and the global watermark gap stays at about 32 s, the 30 s watermark plus about one micro-batch. In the example this gap decided the alert delay, but in my query it does not, because update mode writes a row as soon as it changes. A problem is paged in the first micro-batch that sees its third crash, so the delay is mostly the time of one micro-batch.

The third crash is usually near the end of the interval, which is why the p50 is 1.1 s after the interval ends, and some pages even come before the interval is over. The slow pages are the problems where one of the first three crashes arrived late, because the page can only come when that crash arrives, up to 30 s later. That is why the p95 is 19.5 s, just under the limit of 20 s, and the delay there comes from the late records, not from the query.

![alt text](ui-state.png)

Spark keeps one count per interval and user, between about 2,100 and 2,700 rows. It also keeps users with only 1 or 2 crashes, because the filter for more than 2 crashes runs after the counting, and a late crash can still turn them into a problem. With a 30 s watermark about 4 intervals are open at the same time, each with about 600 users with a severe crash, which gives about 2,500 rows. The graph looks like a saw, the state grows while new counts come in, and it drops every 10 s when the watermark passes an interval and Spark deletes it.

The late rows dropped by the watermark stay at 0, so my query lost nothing, because the watermark of 30 s covers the maximum lateness of 30 s. A record that is more than 30 s late would be dropped.

## 3. The pager

In my run the pager got 829 messages and sent 659 pages, one for every problem. It ignored 120 updates and 50 repeats.

The updates come from output mode update, Spark sends a new message whenever the count of a problem changes, for example from 3 to 4 when another crash arrives. The repeats come from the restart, the micro-batch that was written to Kafka but not noted in the checkpoint was written again.

The if in the pager only pages for a key it has not seen before, so it pages once per problem. Without the if, the on-call engineer would get a page for every message, 829 pages for 659 problems, and 170 of them for a problem that was already paged.


## 4. The output of check_all

```
    2 s  query started; writing 2,000 live records/s into `logs`
         watch it in the Spark UI (http://localhost:4040 -> Structured Streaming) and the topic crash_alerts in Kafka UI
   47 s  the query stopped right after writing alerts (simulated crash)
   49 s  query restarted from its checkpoint
  132 s  260,000 records written (13,014 late); waiting until the query has processed them

THE CHECK: 260,000 log records in 130 s, 13,014 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 659 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 1.1 s · p95 19.5 s        MET
  problems paged                                        659 of 659 (100.0 %)
  messages in crash_alerts → pages                      829 → 659
    ignored: repeats (written again after the restart)  50
    ignored: updates (a new count, same problem)        120

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             659 of 659 (100.0 %)          MET
    missing: a problem not in the report                0
    wrong count                                         0
    extra: in the report, but not a problem             0
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 19.5 s, needs ≤ 20 s) · operations team served (100.0 % correct, needs ≥ 99 %)
```