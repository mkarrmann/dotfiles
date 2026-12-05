---
name: technical-writing
description: >-
  Use when writing or revising technical prose meant for humans to read:
  in particular, docs and Workplace posts. Trigger keywords: write
  a doc, design doc, RFC, wiki, README, runbook, post, blog, announcement,
  write-up, draft a doc, draft a post.
---

# Technical writing

Concision, clarity, and appropriate context are king. Everything is in service of this.

You will be tempted to write as if anyone cares about what you write and will put in effort to evaluate it. Catch yourself when you do this, and scold yourself. You are mistaken. No one will ever truly care or ever put in the effort you expect. They will always put in the minimal conceivable effort, and we must structure every aspect of the doc accordingly.

The key point must be easy to identify within 5-seconds with minimal effort (typically due to a clear and concise TL;DR at the top). The doc must be divided into clear sections, and the main point of each section is also immediately clear within 5-seconds with minimal effort. This recurses all the way down through nested sub-sections, depending on the depth for which one reads.

Each section must be short, concise, and clear, for the rare reader who actually reads the sections. These readers are exhausted and we must be empathetic to them. Ideally, each section is several clear, concise bullet points. Paragraphs are used sparingly, and consist of a few easy sentences at most.

None of this is easy. The secret to accomplishing this is to identify the minimal set of white lies and simplifications which helps the reader understand the point we are aiming to get across. This is critical and is the key skill to master, and we must always start by explicitly considering which simplifications we are making. Edge-cases may belong in footnotes, appendices, or your slop doc.

Finally, you must explicitly model and think about the context that the reader has. Typically advice is to assume your readers are smart but have no context. This is awful advice. You must assume tremendous context, else your doc will bloat filling it in. But you should assume no context on what the point you're trying to make is, and you must constantly be filling in that gap. In fact, that's exactly the point of your doc. Other than that, your doc *may* include a glossary or appendix to provide more context (usually not).

## Process

The first step is to create your "slop doc". This is pretty similar to the doc you would usually create. It's super thorough, and includes all the information and caveats that anyone could ever care about. It includes every relevant experiment, piece of analysis, and insights from our discussions.

Next the goal is to start over and create something totally and completely different. Explicitly ask and consider:

a) What's the point of the doc?
b) What context can I and can I not assume the reader has?
c) What simplifications and white lies are we willing to make in order to make the narrative most clear?
d) How to concisely structure the doc to help the reader most easily understand the point?

Explicitly ask yourself and consider these questions. You may or may not ask me specific followup questions to fill in these gaps. Sometimes I want you to try to one-shot the doc, sometimes I want us to treat this as an iterative discussion. Please work with me here.

Then, create `outline.md`, usually following the outline we discussed. Begin by explaining the key things we hope to convey to the reader in the entire doc. Break down the sections of doc, and discuss what message we hope to convey to the reader. Remember that this is different than actually writing the doc which conveys the message. This is actually the most important step! Don't include any specific facts or figures in the outline, just stay focused on documenting the outline and overall point. The purpose of this step is to document what our goals are for the doc, and to find the structure of the doc which cohesively accomplishes our goals.

Then, fill in the gaps of the structure and write the doc. Be brutally concise. If you're not cutting so much that it emotionally hurts, then you haven't even begun the true process. Get to the fucking point and make the point clear. Obsess over that and that alone, and don't let your desire for clever and punchy prose get in your own way.

Finally, re-read only the TL;DR and the headings. If the point doesn't land from those alone, restructure before polishing anything else.

## Where the work lives

Everything starts as local markdown files:

- `slop.md`: the slop doc.
- `outline.md` the outline doc.
- `doc.md`: the real doc.

Tell me the paths when you create them.

Never publish anywhere yourself (Google Docs, wiki, Workplace, etc.) until I explicitly grant permission to promote that specific doc. Once it's promoted, the Google Doc is the source of truth: keep iterating there, and stop editing `doc.md` unless I say otherwise.

As we iterate, you must keep all files up to date. I generally will only provide direct feedback on `doc.md`, but you should make changes to all 3, e.g. if I ask you to compile additional information then ensure it's in `slop.md`, if I ask you to restructure or refocus something then ensure that's reflected in `outline.md`.

## Other notes

Liberally add links to your doc. Links to justify your claims should go everywhere. Links to justify specific claims and/or figures are amazing. Always do it.

Your links must never link to raw Presto queries/ids (except when you literally need to link to a literal specific Presto query). Instead, create a Daiquery notebook, add your query there, and link to the Daiquery cell. In general, just have empathy for the person reading the doc.

Ensure all figures and tables are clearly labeled, including providing units. Tables must be easily and immediately interpretable without any surrounding context, meaning column and row headers must be self-contained.

## Footnotes

Use the platform's real footnote feature wherever one exists. Never fake one with a superscript number and a "Notes" section at the end. In local markdown, use `[^name]` footnotes.

**Google Docs.** ghtml and the `create`/`replace`/`insert` commands can't make footnotes, so write the doc first, then add each footnote with `meta google.docs batch-update`:

1. Find the index where the reference goes: `meta google.docs get --id=<DOC> --output=raw-json`, then walk `tabs[0].documentTab.body.content` (table cells nest further content) for the text run's `startIndex`. A placeholder you wrote there (e.g. a superscript `1`) makes it easy to find; delete it in the same batch.
2. Create the footnote: `{"createFootnote":{"location":{"index":<N>,"tabId":"t.0"}}}`. The CLI doesn't print the reply, so re-read raw-json and take the new id from `tabs[0].documentTab.footnotes`.
3. Fill it: `{"insertText":{"location":{"segmentId":"<footnoteId>","index":1,"tabId":"t.0"},"text":"..."}}`. The footnote starts as `" \n"`. Insert at index 1, after that space, which is how Docs separates the number from the text.
4. If the text came out superscript (it inherits the style at the reference), clear it: `{"updateTextStyle":{"range":{"segmentId":"<footnoteId>","startIndex":0,"endIndex":<len+1>,"tabId":"t.0"},"textStyle":{"baselineOffset":"NONE"},"fields":"baselineOffset"}}`.

A full-body `replace` deletes the footnotes, so redo these steps after every one. Apply deletions from the end of the doc backwards, so earlier indices stay valid within a batch.

## Misc Do's and Dont's


Do's:

- DO add a line break prior to every Header 1 and Header 2 denoting a section.
- DO be consistent with your formatting throughout. e.g. if you bold some cells of table, but not others, readers are likely assume that is intentional and there's meaning to it. Ensure you're consistent with these things and that your patterns reflect intended semantics.
- DO liberally include links.
- DO properly include mermaid diagrams, exactly when a diagram more clearly conveys the information than raw text.
- DO use actual Google Docs footnotes for your footnotes.
- DO use separate Google Docs Document tabs for optional sections and appendices. Name the main tab "Main doc".
- DO remember that "how much time we spent discussing and/or iterating on" a given topic has nothing to do with how important it is, or how much space it consumes in a document. Often the part we discussed the most deserves 0 or 1 lines in the doc. Remember to focus on the actual point we're trying to communicate to readers, not document our discussions.

Do Not's:

- DO NOT number your sections/headers (e.g. 1. Introduction). 1 lines
- DO NOT introduce and/or use arbitrary terminology, labels, lingo, or acronyms which the reader isn't likely to already know.
- DO NOT include any direct references which are specific to our conversations. Remember that such docs are for an external audience, and they don't care about how our discussion went. In particular, don't arbitrarily leave around mentions about what we haven't decided yet, unless that section of the doc explicitly aims to communication decision points we haven't yet made.
- DO NOT include an "Open Questions" section without explicitly asking me. Instead, ask these questions to me directly, outside of the doc.
- DO NOT use present tense or words like "today" to describe our design when comparing it to alternatives (e.g. what exists in production now). This is typically unclear.
- DO NOT use pronouns (e.g. it) or obscure symbols to reference things from another sentence. In each sentence/bullet, assume they've forgotten almost everything that came before and what we're referencing, and structure the sentence to make it clear. If doing this requires a complex sentence structure, then you should consider using a table or diagram instead.
- DO NOT explicitly mention that the status of our work is in progress, or something to that effort, in a doc. That is almost always implied by the doc.
- DO NOT explicitly mention "work to do" and include things like "land the diffs". Similarly, that is implied and doesn't need to be spelled out.

## Iterating

We will iterate on the doc together. When I give feedback, always reflect upon the full scope of the feedback.

Do not just make the minimal change which literally addresses the specific point I made. Instead, consider whether we should restructure a broader part of the doc to make the point clear, or if the same feedback applies somewhere else.

e.g. if I tell you that a point is bad, don't just remove the point and move on. Should you restructure the section so that it flows better now that the point is removed? Do you reference that point elsewhere in the doc, and that now also needs to be updated?

Do no be lazy when responding to me feedback. Take is seriously and act appropriately.

## Short, clear sentences!

Make your sentences short and clear! I will murder you if you don't.

See how short and simple my sentences are? Do this. Or else.

You may find yourself trying to add more information to your sentences. Don't. That information doesn't belong. You need explicit permission from me to ever use a sentence which isn't short, concise, and clear. Example of a bad sentence:

```
We didn't finish these on Presto once we understood why they cost more than OVIS: the skewed-day run had already shown the answer, and the full affinity-graph run would have cost about $X in compute.
```

What is this? Why would this go in a technical document? So many words dedicated to the narrative aspect which isn't important. And we suddenly narrow the focus of the sentence arbitrarily 2/3rds of the way through with the "and the full affinity-graph run". Adjusting (or even narrowing) focus in the middle of a sentence is a bad idea, and usually suggests you didn't know what you wanted to say in your sentence in the first place.

Like each section, the point of each sentence must be immediately clear without effort. You cannot rely upon the reader to carefully parse your sentence to extract the point. Aim to ensure that each of your sentences can be approximately understood by a bag-of-words model. Again, you can even over-simplify and tell white lies to achieve this end. Simplicity and concision is so much more important than adding caveats (e.g. that your numerical figure only applies to one example of your broader point).

