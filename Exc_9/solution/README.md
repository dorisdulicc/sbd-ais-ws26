# Exercise 9: The dashboard, on demand

## 1. My design

Crash report: its work is mostly finding rows. In the example it scanned about 2 million values with a regular expression to find only about 6,700 severe crash records, and counting those few rows was cheap. So I move the finding to write time. An ingestion transform computes a column severe_crash once per record when Pinot reads it from the topic (1 for a severe crash, otherwise 0), and an inverted index on that column lists the rows where it is 1. The query filters on severe_crash = 1 and groups by interval_start and user_id, so it finds its rows with a lookup instead of running a regular expression over every record. Because it only uses columns of the star-tree, Pinot can also answer it from the star-tree in the sealed segments. Precomputing the counts alone would not save much for this panel, because almost every severe crash belongs to a different user, so the work that really had to move was the finding.

Error rate: its work is mostly counting. It has no filter, so it reads and counts every record (2 million in the example), but the result is very small: only 3 statuses per 10-second interval. Many records become a few groups, so the counting should happen at write time, inside the table logs. An ingestion transform computes interval_start once per record, and a star-tree index on interval_start, status, severe_crash and user_id stores the counts already added up when a segment is sealed. The query groups by interval_start, so Pinot reads the counts from the star-tree and only has to read record by record the newest segments that are still being filled.

The raw records stay in logs, with inverted indexes on severity, status and user_id, so new questions can still be asked on them.

An alternative I rejected: a text index on content for the crash report, with the query using TEXT_MATCH(content, 'crash') and the work staying at query time. I tried it. It met the scaling requirement (10,717 records touched per query instead of about 2 million), but it was not fast enough: 104 ms for one query alone and 561 ms at the 95th percentile while the 50 screens refreshed. Because both panels share the 2 cores, it also slowed down the error rate to 485 ms at the 95th percentile, even though the error rate alone took only 21 ms. Pinot has to search the text index in every segment for every query and add every new record to it, which costs too much CPU on 2 cores. Computing severe_crash once per record turns the search into a simple lookup.

What it costs: there is one table, logs, with all raw records. After the check it held 2,360,000 rows in 172 MB of sealed segments. Besides the original columns, every record has the two derived columns interval_start and severe_crash, content is stored without a dictionary, there are inverted indexes on severity, status, user_id and severe_crash, and every sealed segment has a star-tree with the counts for each combination of interval_start, status, severe_crash and user_id. For comparison, the example stored its records in 423 MB (content with a dictionary), and the version with the text index needed 240 MB. The work at write time is the crash rule, a regular expression on content that Pinot runs once per record when it reads it, and building the star-tree when a segment is sealed.

A new panel next month, for example crashes of any severity, would not fit the current tables. The column severe_crash only marks High and Critical crashes, and its rule is fixed when a record is read: records read before a change keep the old value. I would add a new derived column, for example any_crash (1 if content mentions a crash, whatever the severity), to the schema and the transforms, add it to the star-tree and the inverted index, and then recreate the table so that Pinot reads the topic again from the first offset and computes the new column for the old records too. That only works as long as Kafka still keeps the old records. Until then, the new panel can be answered from the raw records in logs with a regular expression, which is slow (about 2 s, like the example's crash report) but needs no change to any table.

## 2. Inside Pinot

![Query Console: my crash report and the work it did](ui-stats.png)

The crash report is the panel my design made faster. In check_all, the example's crash report scanned 2,033,311 values to find its rows, took 2,165 ms alone, and the screens waited 5,000 ms (p95) because the queries piled up. My version touched 14,568 records per query in total and the screens got their answer in 71 ms (p95). In the Query Console, on the same table, my query took 19 ms: 18,072 records read, 360 values scanned to find the rows and 45,481 values read to count them. The example's query took 1,665 ms: 18,779 records read, 786,311 values scanned to find the rows and 37,558 values read to count them. Both returned the same 751 rows. (The example scanned fewer values here than in check_all because my table has an inverted index on severity, so its regular expression only had to check the High and Critical records.) So almost all of the saving is in finding the rows: about 2,000 times fewer values scanned and about 88 times faster, while reading and counting cost about the same.

The error rate also got much cheaper: it read 240,226 records per query instead of 2,000,000. Almost all of them are the 240,000 records in the 4 consuming segments, which have no star-tree yet. The sealed segments answered with only 226 precomputed rows from their star-trees.

![EXPLAIN PLAN, top part](ui-plan1.png)

![EXPLAIN PLAN, bottom part](ui-plan2.png)

The plan does not fit on one screen, so it is in two screenshots. Read from the bottom up, Pinot uses two plans for the crash report. For the 21 sealed segments, the operator FILTER_STARTREE_INDEX does the work: it walks the star-tree to the entries with severe_crash = 1, and PROJECT reads count__*, the counts that were added up when the segment was sealed, so GROUP_BY only sums precomputed counts. For the 4 consuming segments, which have no star-tree yet, FILTER_INVERTED_INDEX finds the rows with severe_crash = 1 by a lookup in the inverted index, and GROUP_BY counts those few rows. COMBINE_GROUP_BY then merges the results of all segments, and BROKER_REDUCE keeps only the groups with more than 2 crashes. No plan uses a full scan.

![Metadata of a sealed segment](ui-segment.png)

Pinot remembers how far it has read the topic in its segments. Each segment belongs to one partition and stores the range of Kafka offsets it holds. The sealed segment logs__0__0 holds partition 0 from offset 0 to offset 100,000 (segment.realtime.startOffset and segment.realtime.endOffset), and its status is DONE. Pinot uses no consumer group: after a restart it continues after the end offset of the last sealed segment and reads the records of the consuming segment again. This is architecture B of Exercise 7, the lake is the truth: the position is kept together with the data and not in a separate state file, so the data and the position cannot disagree.

Late records are counted without a watermark because Pinot computes every panel when a screen asks for it. A late record is simply one more row in a segment, and its interval_start comes from its own timestamp, so the next query counts it in the right interval. No result is ever final, so there is nothing to close and no reason to wait. In the check, 6,019 of the 120,000 live records were up to 30 s late, and both panels were still 100 % right, with a delay of 0.0 s (p95).

The cost compared with Exercise 8: the stream job did its work once per record and kept only the unfinished counts as state, which the watermark allowed it to forget. Pinot instead keeps every raw record (172 MB here, growing with the log) and computes the panels again at every refresh, 10 times per second, so it needs the inverted index and the star-tree to keep each query cheap. A row for an interval can also still change when late records arrive, so the dashboard shows corrections instead of final results. In Exercise 8 that was a choice between waiting for the watermark and alerting early and correcting later. Finally, nothing is pushed: an alert would need someone or something to ask the dashboard again and again.

## 3. Output of check_all

```
tables logs created; Pinot reads the topic `logs` (2,240,000 records) into them
  ...   0 s  records read: logs: starting
  ...  15 s  records read: logs: starting
  ...  31 s  records read: logs: 1,200,000
  ...  46 s  records read: logs: 1,772,530
  ... all of the topic read after 61 s
   66 s  writing 2,000 live records/s into `logs` for 60 s; from 5 s on, 50 screens refresh the dashboard every 5 s (10 refreshes/s, both panels)
  116 s  450 dashboard refreshes done; waiting for the last answers
  126 s  120,000 live records written (6,019 late); waiting until Pinot has read them

THE CHECK: Pinot read the topic (2,240,000 records before the check) into logs in 61 s;
           then 120,000 live records in 60 s, 6,019 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           147 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 21 ms · p95 71 ms             MET
    time per answer alone (one query, nothing else running) 92 ms
  error rate: time per answer, 50 screens refreshing        p50 11 ms · p95 41 ms             MET
    time per answer alone (one query, nothing else running) 71 ms

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   14,568                            MET
    values scanned to find the rows (filter)                360
    records read (the rows found)                           14,208
    values read to count them (aggregate)                   35,454
  error rate: records touched per query                     240,226                           MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           240,226
    values read to count them (aggregate)                   480,678

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.0 s · p95 0.0 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  147 of 147 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       17 ms                             MET
  which IP addresses caused the most vulnerability alerts?  841 ms                            MET

COST: what the tables store
  logs: rows                                                2,360,000
  logs: size of its sealed segments                         172 MB

RESULT: fast · scales · fresh · correct · new questions answered
```