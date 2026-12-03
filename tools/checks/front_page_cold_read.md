# Front page cold read — board 12819
Checked against board 12814 (approved copy) and board 12817 (wording corrections).
File read: C:\Users\T480\Desktop\guardops-install\docs\index.html

## 1. Approved copy word for word
PASS. Every line from boards 12814 and 12817 appears word for word.
Hero h1 "You built it. Now prove it." present. Hero paragraph and bold "Hand it over with the invoice." present.
Block 2 heading and both paragraphs present.
Block 3 panel heading "This is what you hand the client." and all five sample rows present.
Board 12817 FIX 1 applied: MISSING row reads "Nothing in this database sends it - no scheduled job, and no record of a single send."
Board 12817 FIX 2 applied: DELETED row body reads "Nothing is missing between the picture taken when the job started and the picture taken now. Proof - 0 removals between 2 pictures, 31 days apart"; row heading "Nothing was deleted" kept.
Block 4 "Three moments" — all three bold phrases and sentences present.
Block 5 heading and both paragraphs present.

## 2. Copy not on board 12814
DEFECT — two lines appear that were not in the approved copy.

Line 421: `<p class="mkt-label">Delivery proof</p>` above the sample block. Board 12814 specifies no label for this section, only the heading "This is what you hand the client." The word "Delivery proof" then appears a second time inside the dark panel header, so it shows twice.

Line 469: `<p class="mkt-close">Prove your first project free and hand the report over with the invoice.</p>` before the final CTA link. Board 12814's CLOSING section gives only structural instructions (keep links); no selling sentence at this position was approved.

## 3. Claims beyond what GuardOps can see
PASS. No new overclaiming language found. The two lines corrected by board 12817 are gone. "Nothing in this database sends it" and "Nothing is missing between the picture taken when the job started and the picture taken now" are properly scoped to what a database comparison can show.

## 4. Price on the page
DEFECT — ld+json structured data at line 16 contains `"price":"0"` and `"price":"25"`. Not visible in rendered copy but present in the page HTML. Board 12814 says "Do not add a price anywhere on this page." These prices appear to have been carried forward rather than added fresh by this job, but they are on the page.

## 5. Jost font and colours
Jost font link at line 20 present. No new font family introduced. DEFECT on colours: two colours that do not exist in the page's `:root` CSS variables were introduced as hardcoded inline values. `#50C878` appears on both DELIVERED label rows (lines 430 and 435). `#E8A030` appears on the ADDED label row (line 444). The existing palette has no green and no amber variable; both are new. The red used on MISSING and DELETED (`#FF4D3D` inline) matches the existing `--found` variable value but is written as a hardcoded hex rather than `var(--found)`.

## 6. State labels and proof lines
State labels: PASS — DELIVERED (×2), MISSING, ADDED, DELETED all present.

Proof lines naming source: FAIL — no individual proof line names the specific database it was read from. DELIVERED row 1 says "the database itself" without naming it. DELIVERED row 2 names neither a database nor a table. MISSING row says "this database" without naming it. ADDED and DELETED rows name no source. The panel header says "Client booking app" (an app name, not a database identifier) and "Checked against the agreed job" but the proof texts in each row do not say which database they were read from.
