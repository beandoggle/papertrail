# Paper Trail — Design Document

**Status:** v1.0 (Design Decisions Complete — Ready for Implementation)  
**Platform:** macOS (Native App — Swift / SwiftUI + AppKit, Apple Silicon target)  
**Core Philosophy:** *Your files and folders are the database.* Paper Trail is a smart filing assistant and browser whose source of truth lives directly inside standard PDF XMP metadata and real filesystem directories—never locked inside a proprietary catalog.

---

## 1. Goals & Non-Goals

### Goals
- **Zero Lock-In / Filesystem-First:** Any document organized by Paper Trail can be browsed in Finder, searched in Spotlight, or backed up/copied from a NAS without Paper Trail installed.
- **Document-Embedded Authority:** All metadata labels are written into the document's XMP packet (Dublin Core + XMP Basic). If the cache database is deleted or the folder is opened on another Mac, Paper Trail reconstructs its state purely by scanning the files.
- **Fast, Local, Private Ingestion:** Automatic OCR and lightweight local AI classification run entirely on-device—no cloud uploads of sensitive tax, insurance, or financial documents.
- **Adaptive Organization:** The local AI learns from user corrections so vendor names, document types, and naming conventions quickly match personal filing habits.
- **Finder-Native Review Workflow:** Users can batch-import (via watch folder, drag-and-drop, or `File > Import…`), filter to recently imported items, inspect/edit metadata alongside a PDF preview and extracted OCR text, and let Paper Trail rename/move files automatically.

### Non-Goals
- Not a full expense tracker, accounting ledger, or OCR line-item receipt parser (no line-item/tax-rate splitting).
- Not a cloud sync service (sync/storage is handled by the user's filesystem, NAS mount, iCloud Drive, or Syncthing).
- Not a heavy PDF editor (no form filling, redaction, or markup beyond viewing, OCR layering, and metadata tagging).

---

## 2. Architecture Overview

Paper Trail operates with a **File-Authoritative, Cache-Indexed** architecture:

```
┌─────────────────────────────────────────────────────────────────────────┐
│                             Paper Trail App                             │
│                                                                         │
│  ┌──────────────┐   ┌───────────────────────┐   ┌────────────────────┐  │
│  │ Import Layer │──▶│  Ingestion Pipeline   │──▶│  Filing & XMP      │  │
│  │ - Watch Dir  │   │  1. Convert to PDF    │   │  Engine            │  │
│  │ - Drag/Drop  │   │  2. Vision OCR + Text │   │  - Write XMP/Info  │  │
│  │ - File Menu  │   │     Layer Injection   │   │  - Move/Rename     │  │
│  └──────────────┘   │  3. Local AI Classify │   │  - Atomic NAS Safe │  │
│                     └───────────────────────┘   └─────────┬──────────┘  │
│                                                           │             │
│  ┌────────────────────────────────────────────────────────▼──────────┐  │
│  │                 SQLite Cache ("Paper Trail Database")             │  │
│  │  - Indexed metadata mirror + FTS5 OCR text search                 │  │
│  │  - Import queue & "Recently Imported" / review state              │  │
│  │  - Few-shot correction history & embeddings for AI adaptation     │  │
│  └───────────────────────────────────────────────────────────────────┘  │
└───────────────────────────────────┬─────────────────────────────────────┘
                                    │ Reads / Writes Authoritative Files
                                    ▼
┌─────────────────────────────────────────────────────────────────────────┐
│                     Designated Paper Trail Folder                       │
│                        (Local Disk or NAS Mount)                        │
│                                                                         │
│  Paper Trail Database.ptdb   (or .papertrail bundle / hidden dotfile?)  │
│  ├── Receipts/                                                          │
│  │   └── Costco/                                                        │
│  │       └── 2026-12-13.pdf                                             │
│  ├── Statements/                                                        │
│  │   └── Chase/                                                         │
│  │       └── 2026-11-30 Checking Statement.pdf                          │
│  └── Documents/                                                         │
│      └── Geico/                                                         │
│          └── 2026-12-01 Policy.pdf                                      │
└─────────────────────────────────────────────────────────────────────────┘
```

### Key Architectural Principle: Reconciling Cache vs. Filesystem
- **On File Open / Library Load:** Paper Trail compares the SQLite cache (`mtime`, file size, inode/relative path) against the folder tree. Any files added, moved, or edited externally (e.g., via Finder or another Mac) are re-scanned, their XMP metadata is parsed, and the cache updates automatically.
- **On Metadata Edit in App:** Paper Trail writes the updated XMP stream (and PDF Info dictionary) to a temporary file, atomically replaces the target file, moves/renames it to match `<Root>/<Type>/<Author>/<Date>[ Title].pdf`, and updates the SQLite cache.

---

## 3. Storage, Folder Structure & "Paper Trail Database"

### 3.1 Filesystem Layout Convention
Path template derived deterministically from metadata:
```
<Library Root>/<Document Type>/<Author or Source>/<YYYY-MM-DD>[ <Title>].pdf
```
- **Example 1 (Receipt with concise title):** `Paper Trail Folder/Receipts/Costco/2026-12-23 Costco Sunnyvale.pdf`
- **Example 2 (Document with title):** `Paper Trail Folder/Documents/Geico/2026-12-01 Policy.pdf`
- **Example 3 (Title omitted):** `Paper Trail Folder/Receipts/Costco/2026-12-13.pdf`
- **Collision handling:** If a target filename already exists in `<Type>/<Author>/`, append a counter (`2026-12-23 Costco Sunnyvale (2).pdf`) unless a content SHA-256 check shows it is an exact duplicate (prompting/skipping duplicate imports).
- **Filename sanitization:** Strip or replace filesystem-unsafe characters (`/`, `:`, `\0`, leading `.`) cleanly when mapping `Author` or `Title` to folder/file names.
- **Missing fields fallback:** If `Author` or `Date` cannot be determined on import, place in `<Library Root>/_Inbox/` or `<Type>/Unsorted/` until reviewed, or use file creation date + `Unknown` until the user corrects it.

### 3.2 The "Paper Trail Database" File
Placed directly inside the root of the chosen folder (e.g., `Paper Trail Database.ptdb`), keeping the entire cache self-contained with the documents.
- **Role 1 (Marker & Finder Entry Point):** Registered as a custom macOS Document Type (`UTExportedTypeDeclarations` in `Info.plist`) with a custom Paper Trail document icon. Double-clicking it in Finder launches Paper Trail and switches to that folder.
- **Role 2 (Self-Contained SQLite Cache & Learning Store):** A single-file SQLite database stored inside the library folder containing:
  - `documents`: relative path, content hash, mtime, extracted XMP fields, `imported_at`, `review_status`, `ocr_text`, `ocr_source` (`native` / `vision_auto` / `vision_forced`).
  - `documents_fts`: SQLite FTS5 virtual table for instant full-text search across OCR text and `dc:description` (crucial when the folder is on a NAS where Spotlight isn't active!).
  - `correction_exemplars`: local `(ocr_snippet, embedding, predicted_metadata, corrected_metadata)` used to improve future classifications.
  - `settings`: watch folder bookmark (security-scoped), naming preferences, known Document Types.

> **NAS Locking & Performance Strategy:** SQLite's default WAL mode relies on shared memory (`mmap` on `-shm` files), which can corrupt or fail over SMB/NFS network mounts. When opening a database on a network volume (`NSURLVolumeIsLocalKey == false`), Paper Trail explicitly configures `PRAGMA journal_mode = DELETE; PRAGMA synchronous = NORMAL;` with connection pooling/single-writer serialization so the entire database stays safely in one file inside the NAS folder. *(If SMB query latency ever becomes noticeable at large scale, an optional local read-mirror in `~/Library/Caches` can be added later without changing the file format.)*

### 3.3 Nested Database Detection (Parent & Child Safety Check)
When the user chooses **File > Open Folder…** (or designates a new library folder):
1. **Parent Check:** Walk upward from the selected directory toward the volume mount point / root (`/`), checking each ancestor directory for a `Paper Trail Database` marker file.
2. **Child Check:** Walk downward through subdirectories of the selected folder (skipping hidden/system dirs like `.Trash`, `.Spotlight-V100`, `@eaDir`, `#recycle`) looking for any existing `Paper Trail Database` marker file. (To keep NAS scans snappy, check depth-first with an async progress/cancel sheet if the directory is huge.)
3. **Conflict Prompt:** If any parent or child directory already contains a `Paper Trail Database` file:
   - Present a clear alert sheet showing the exact path(s) of the conflicting database(s).
   - Offer actions:
     - **Open Existing Library** (switch to the discovered parent/child library instead)
     - **Cancel**
     - **Proceed Anyway** (explicitly warned that nested libraries may cause duplicate indexing or conflicting moves)

---

## 4. Metadata Schema & XMP Mapping

### 4.1 Core Fields (Lightweight Set)
| App Field | Meaning | Example | Required? |
| :--- | :--- | :--- | :--- |
| **Document Type** | Top-level folder category | `Receipts`, `Statements`, `Documents` | Yes |
| **Author / Source** | Company, institution, or sender | `Costco`, `Geico`, `Chase`, `IRS` | Yes (fallback `Unknown`) |
| **Title** | Short distinguishing name (used in filename for all types, including receipts) | `Costco Sunnyvale`, `Policy`, `Checking Statement` | Optional (suggested by AI) |
| **Date** | Document / transaction date | `2026-12-23` | Yes (fallback file date) |
| **Description** | AI-generated 1-sentence summary to improve Spotlight & FTS search | `Costco warehouse receipt for groceries and household supplies totaling $60.26.` | Optional |
| **Review Status** | Proofread / processed state for recently imported items | `Needs Review` or `Reviewed` | Yes (default `Needs Review`) |

### 4.2 Mapping to XMP Basic & Dublin Core
To ensure native compatibility with Adobe XMP, macOS Preview, `mdls`/Spotlight, ExifTool, and other archival tools, Paper Trail writes both **XMP (RDF/XML)** and mirrors standard keys to the **PDF Info Dictionary** where applicable.

| App Field | XMP Namespace & Property | PDF Info Dict Mirror | macOS Spotlight (`mdls`) Key | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **Document Type** | `dc:type` (primary) + `dc:subject` (keyword tag) | `/Subject` or `/Keywords` | `kMDItemKeywords` (via `dc:subject`) | `dc:type` is the exact Dublin Core semantic match ("Nature or genre of the resource"), while mirroring into `dc:subject` ensures Spotlight (`mdfind`) indexes it reliably out of the box. |
| **Author / Source** | `dc:creator` (ordered `rdf:Seq`) | `/Author` | `kMDItemAuthors` | Standard Dublin Core creator field. |
| **Title** | `dc:title` (`rdf:Alt` `"x-default"`) | `/Title` | `kMDItemTitle` | Stored both in `dc:title` and as the descriptive filename suffix (`2026-12-23 Costco Sunnyvale.pdf`). |
| **Date** | `xmp:CreateDate` & `dc:date` | `/CreationDate` | `kMDItemContentCreationDate` | Stored in ISO 8601 (`YYYY-MM-DD`) to avoid timezone day-shift bugs. |
| **Description** | `dc:description` (`rdf:Alt` `"x-default"`) | — | `kMDItemDescription` | Concise AI-generated summary (editable by user) indexed by Spotlight and SQLite FTS5. |
| **Review Status** | `xmp:Label` | — | — | Standard XMP Basic label (`"Needs Review"` / `"Reviewed"`), surviving across Macs even if cache is rebuilt. |
| **Metadata Modified** | `xmp:MetadataDate` | `/ModDate` | `kMDItemContentModificationDate` | Updated whenever Paper Trail writes XMP. |
| **App Identifier** | `xmp:CreatorTool` | `/Creator` | `kMDItemCreator` | e.g., `"Paper Trail 1.0"` |

> **Timezone Pitfall Prevention:** Dates on receipts/statements have no time-of-day. Writing `2026-12-13T00:00:00Z` can display as `Dec 12` in PST (`UTC-8`). Paper Trail should store `dc:date` as date-only `2026-12-13` and `xmp:CreateDate` at noon local or `YYYY-MM-DD` per XMP Date spec.

### 4.3 Spotlight & NAS Considerations
- **Local Volumes:** macOS Spotlight's built-in `PDF.mdimporter` indexes `dc:title`, `dc:creator`, `dc:subject`, `xmp:CreateDate`, and the embedded PDF text layer automatically. After writing a file, Paper Trail can optionally trigger `mdimport` if needed.
- **NAS (SMB) Volumes:** macOS Spotlight *does not* index remote SMB shares unless the NAS runs a Spotlight-compatible server (e.g., Samba `mdssvc` / Synology Universal Search integration). Even then, custom XMP tags vary by NAS indexer. Paper Trail's internal **SQLite FTS5** index guarantees instant full-text and metadata search inside the app regardless of whether the NAS supports Spotlight.

---

## 5. Document Conversion, OCR & XMP Libraries

### 5.1 Image-to-PDF Conversion & OCR Libraries
**Recommendation: Use built-in macOS Apple frameworks first—zero third-party OCR binaries needed.**

| Capability | Recommended Library / API | Pros | Cons / Caveats |
| :--- | :--- | :--- | :--- |
| **OCR Engine** | **Apple Vision** (`VNRecognizeTextRequest` / `RecognizeTextRequest` in Swift Vision API) | Fast Neural Engine execution on Apple Silicon; `.accurate` mode handles skewed receipts, thermal paper, multi-language, and rotation; completely offline; no GPL/binary bloat. | Requires macOS 13+ (best accuracy on macOS 14/15/26+). Doesn't output PDF directly—must draw invisible text layer yourself. |
| **Image → Searchable PDF** | **CoreGraphics (`CGContext` PDF) + CoreText + ImageIO (`CGImageSource`)** | Native multi-page TIFF, PNG, JPG, HEIC decoding via `ImageIO`; draws original image + invisible text (`CGTextRenderingMode.invisible`, PDF mode `3 Tr`) at exact Vision normalized coordinates. | Care needed with image DPI/EXIF orientation (`kCGImagePropertyOrientation`) and page sizing (Letter/A4 scaling vs pixel bounds). |
| **Existing PDF Detection** | **PDFKit (`PDFDocument`, `PDFPage`)** | Built-in text extraction (`page.string`) to check if an incoming PDF *already* has valid searchable text (skip OCR if text density is high and non-garbled). | `PDFKit` cannot write arbitrary raw XMP streams directly! |
| **Alternative OCR** *(Fallback)* | **Tesseract (`SwiftyTesseract`)** or **OCRmyPDF** | Mature open-source ecosystem; `OCRmyPDF` handles PDF/A well. | Heavy Python/Ghostscript/Leptonica dependency footprint; slower and generally worse on angled/crumpled phone photos of receipts than Apple Vision. |

#### Handling Raster Images, Partial-Text PDFs & OCR Controls
1. **All Raster Image Inputs (`.png`, `.jpg`, `.jpeg`, `.tiff`, `.heic`, `.webp`, etc.):**
   - Always convert to a searchable PDF so every document in the filing cabinet shares one uniform format with selectable text and XMP metadata.
   - Decode via `ImageIO` (handling multi-page TIFFs page-by-page and respecting EXIF orientation).
   - Run Vision `VNRecognizeTextRequest` (`.accurate`, `usesLanguageCorrection = true`) and render a searchable PDF with an invisible selectable text layer (`3 Tr`) + XMP stream.
2. **PDF Inputs (`.pdf`) — Avoiding Preview.app's "Partial Text" Blind Spot:**
   - Preview.app skips OCR whenever a PDF contains *any* text—even a tiny scanner watermark, page number, or header on an otherwise scanned raster page.
   - Paper Trail inspects each page using **both** text density and raster image coverage:
     - **Digital PDF:** Substantial selectable text across pages → preserve original vector text/pages untouched and inject XMP.
     - **Scanned or Partial-Text PDF:** If a page has zero text *or* sparse text (e.g., `< 80` meaningful characters alongside a large raster image covering `> 50%` of the page), treat that page as needing OCR, rasterize at 300 DPI, and run Vision OCR.
3. **Manual OCR Controls in UI (`Force OCR` & `Reset OCR`):**
   - **Force OCR:** Rasterizes every page at 300 DPI, runs Vision OCR unconditionally (ignoring any partial/broken embedded text layer), writes a clean invisible OCR text layer, and updates the SQLite FTS cache + re-offers AI metadata extraction if requested.
   - **Reset OCR:** Strips Paper Trail's cached/injected OCR text state (restoring the pre-OCR raw PDF text or clearing OCR text for re-processing) so the user can recover cleanly from bad OCR or test clean re-extraction.

### 5.2 Writing XMP Metadata into Existing & Signed PDFs
**Critical Technical Detail:** `PDFKit`'s `PDFDocument.write(to:options:)` only exposes basic PDF Info keys and **drops or ignores custom XMP packets**. And redrawing a complex PDF (like a tax form or bank statement) through `CGContext` can flatten interactive forms, annotations, or bloat file size.

**Lossless XMP Injection:**
- Wrap **`qpdf`** (C++ lossless PDF structure library) or a Swift incremental PDF catalog `/Metadata` stream writer + **Swift XML/RDF builder** to update `/Metadata` and `/Info` without touching page content streams, fonts, or form fields.

**Handling Digitally Signed PDFs (Single-File Container Encapsulation):**
Modifying a cryptographically signed PDF (e.g., notarized documents, certain tax/bank statements) invalidates its digital signature. Paper Trail detects `/Sig` signature fields before writing XMP and encapsulates the document into a single container PDF:
- Create an outer PDF containing the rendered visual pages + searchable invisible OCR text layer + authoritative Paper Trail XMP metadata.
- Embed the **untouched, byte-identical signed original PDF** inside the outer PDF's `/EmbeddedFiles` attachment dictionary (via `qpdf`).
- Only one file lives in `<Type>/<Author>/…`; Spotlight and Preview work normally, and the original signed PDF can be extracted anytime via **"Export Original Signed PDF"** in the inspector/menu (or via standard PDF attachment viewers).

---

## 6. Local AI Model & Adaptive Learning

The user wants a **lightweight local model** that reads the OCR text, fills out `Document Type`, `Author/Source`, `Title`, and `Date`, decides the folder, and **learns from user choices**.

### 6.1 Candidate Local Models & Frameworks

| Option | Footprint & Requirements | Strengths | Weaknesses |
| :--- | :--- | :--- | :--- |
| **A. Apple Foundation Models (`SystemLanguageModel`)** | **0 MB app download**; built into macOS 26+ on Apple Silicon (Apple Intelligence enabled). | Native Swift `@Generable` structured output (guaranteed valid `DocType`, `Author`, `Title`, `Date` structs!); runs on Neural Engine; zero model management. | Requires macOS 26+ & Apple Silicon with Apple Intelligence enabled; cannot fine-tune weights directly (learns via prompt/RAG exemplars). |
| **B. MLX Swift (`mlx-swift-lm`) + Quantized Small LLM** (e.g., `Qwen3-1.7B-4bit`, `Gemma-3-1B/4B-4bit`, or `Llama-3.2-3B-4bit`) | ~1–2.5 GB on-disk model download (cached in Application Support). | Works on any Apple Silicon Mac regardless of Apple Intelligence setting; supports JSON/grammar-constrained output; **supports local LoRA fine-tuning** on user's correction history! | Requires managing model download (~1.5 GB) and ~2–3 GB unified RAM during inference. |
| **C. Hybrid Rule/NER + `CreateML` / `NaturalLanguage` (`NLModel`)** | < 10 MB; runs on any Mac (including Intel). | Instant (<20ms); deterministic date/regex extraction + `NLTagger` organization NER + `CreateML` text classifier retrained on-device in seconds as user files documents. | Weaker zero-shot understanding on unseen companies or nuanced document titles compared to an LLM. |

### 6.2 Recommended Strategy: **Apple Foundation Models + Adaptive Few-Shot Memory**

Targeting Apple Silicon Macs (such as M2 Pro) running macOS 26+, Paper Trail uses **Apple Foundation Models (`SystemLanguageModel`)** as the primary engine (with an optional MLX fallback only if Apple Intelligence is disabled), paired with a **Correction Memory (RAG Few-Shot Learning)**:

1. **Deterministic Pre-Extraction:**
   - Extract candidate dates (`NSDataDetector` for dates) and amounts/keywords to narrow context and catch OCR formatting quirks.
   - Trim long multi-page documents intelligently (Page 1 header/body + last page summary, up to ~2,500 tokens—most receipts, bills, and statements put Vendor, Type, and Date on Page 1).
2. **Correction Memory Retrieval (How it learns from user choices):**
   - Every time the user confirms or corrects a document's metadata, Paper Trail saves an exemplar:
     - Normalized OCR text fingerprint + vector embedding (using Apple `NLEmbedding`)
     - Verified `(Document Type, Author/Source, Title, Date, Description)`
   - Also maintain a **Canonical Vocabulary** of the user's existing folders (`Document Types` and `Author/Source` folder names already in the library, e.g., `Costco`, `Geico`, `PG&E`—preventing drift like `COSTCO WHOLESALE #423` vs `Costco`).
3. **Structured Inference Prompt:**
   - Provide the model with:
     1. The user's existing `Document Types` and known `Authors` list.
     2. The top 3–5 most similar previously corrected documents from the library as few-shot examples (showing preferred title style, e.g., `Costco Sunnyvale` for receipts).
     3. The new document's OCR text + file creation date hint.
   - Output a strongly-typed struct (`@Generable` in Foundation Models):
     ```swift
     @Generable
     struct DocumentClassification {
         var documentType: String       // e.g., "Receipts"
         var authorOrSource: String     // e.g., "Costco"
         var title: String?             // e.g., "Costco Sunnyvale" or "Policy"
         var dateISO: String            // e.g., "2026-12-23"
         var description: String        // 1-sentence search summary for dc:description
         var confidence: Double         // 0.0 - 1.0
         var reasoning: String          // brief explanation shown in UI tooltip
     }
     ```
4. **Immediate Adaptation:**
   - The very *next* time a Costco receipt or Geico letter arrives, the retrieved exemplar + canonical `Author` list steers the model to pick `Costco` / `Receipts` and the preferred title format immediately—zero training wait time.
   - *(Optional Phase 2)* Once the user has >= 50 verified documents, an on-device `MLTextClassifier` (`CreateML`) can run as a fast pre-classifier alongside the Foundation Model.

---

## 7. User Journey & UI Design

### 7.1 Primary Workflows
1. **Onboarding / Open Folder:**
   - User opens an existing folder or creates a new one (e.g., `/Volumes/NAS/FilingCabinet`).
   - App runs the parent/child `Paper Trail Database` conflict check.
   - User optionally designates a **Watch Folder** (e.g., `~/Downloads` or `~/Desktop/Scanner Inbox`).
2. **Ingestion (Automatic or Manual):**
   - **Watch Folder:** `DispatchSource` / `FSEvents` watches for new files (waiting until file size stabilizes), **moves** them into the library after conversion/filing.
   - **Drag & Drop / `File > Import Documents…` (`⌘I`):** Prompts the user with a clean dialog asking whether to **Move** or **Copy** the source files (with an optional "Apply to all in batch" toggle).
   - **Import Pipeline:** Non-PDF images are converted to PDF; smart OCR runs if needed; Apple Foundation Model populates `Document Type`, `Author`, `Title`, `Date`, and `Description`; `xmp:Label` is set to `"Needs Review"`; file is written to `<Type>/<Author>/<Date> <Title>.pdf`.
   - **Duplicate Handling (Non-Blocking Batch Alert):** If an imported file matches an existing SHA-256 hash in the library, Paper Trail still imports it (with `(2)` suffix if needed), marks it `Needs Review` (with a duplicate badge/flag), and displays a summary alert at the end of the import batch so multi-file imports are never interrupted mid-run.
3. **Review & Browse (Widescreen Finder-Style Column Layout):**
   Instead of a separate left sidebar + columns, **Views** and **Document Types** are unified into **Column 1**, maximizing horizontal screen space on widescreen Macs so the **Preview / OCR / XMP Viewer** and **Metadata Inspector** sit cleanly side-by-side to the right of the columns:
   - **Column 1 (Views & Document Types):**
     - *Smart Views:* `Recently Imported`, `Needs Review`, `All Documents` (filtering which folders/files appear in Columns 2 & 3, or showing all matching items cleanly).
     - *Divider*
     - *First-Level Folders (Document Types):* `Receipts`, `Statements`, `Documents`, etc.
     - *Footer:* Live Watch Folder status indicator.
   - **Column 2 (Author / Source):** `Costco`, `Geico`, `Chase`, `PG&E`, …
   - **Column 3 (Documents):** `2026-12-23 Costco Sunnyvale.pdf`, `2026-12-01 Policy.pdf`, … with amber review status dot for `Needs Review`.
   - **Center-Right Pane (Document Viewer — `PDFView` / `OCR Text` / `Raw XMP`):**
     - Segmented switcher: `PDF Preview` | `OCR Text` | `Raw XMP`.
     - Explicit OCR toolbar controls: **`Force OCR`** (re-OCRs all pages even if partial text exists) and **`Reset OCR`** (clears Paper Trail's OCR layer/cache).
   - **Far-Right Pane (Metadata Inspector):**
     - Editable fields: `Document Type`, `Author / Source`, `Title`, `Date`, `Description` (`dc:description`), and `Status` (`Needs Review` / `Reviewed`).
     - Live Destination Path preview (`Receipts / Costco / 2026-12-23 Costco Sunnyvale.pdf`).
     - **`Save & Mark Reviewed`** (`⌘↩`): Writes XMP, moves/renames file if changed, logs correction exemplar for AI learning, updates `xmp:Label = "Reviewed"`, and advances to the next unreviewed item.

---

## 8. Finalized Design Decisions

All core architectural and product decisions are locked in:

- **Formats:** Convert all non-PDF image inputs (TIFF, PNG, JPG, HEIC, etc.) to searchable PDFs on import.
- **Import Move/Copy:** Watch folder **moves** files; Drag-and-drop and `File > Import…` **prompt** Move vs. Copy.
- **Titles:** Generate concise titles for all document types, including receipts (e.g., `2026-12-23 Costco Sunnyvale.pdf`).
- **Database Placement:** Keep the SQLite cache inside the Paper Trail folder (`Paper Trail Database.ptdb`) using NAS-safe `DELETE` journal mode on network mounts (revisit local caching only if NAS performance demands it).
- **AI Engine:** Apple Silicon target using Apple Foundation Models (`SystemLanguageModel`) + RAG few-shot correction memory.
- **Metadata Extensions:** Include `xmp:Label` (`Needs Review` / `Reviewed`) and AI-generated `dc:description` for better search.
- **OCR Controls:** Smart partial-text detection on import + manual **Force OCR** and **Reset OCR** buttons in the viewer.
- **Signed PDFs:** Encapsulate untouched signed originals inside an outer container PDF via `/EmbeddedFiles`, with a one-click **Export Original Signed PDF** action.
- **Duplicate Imports:** Import and mark duplicates as `Needs Review`, then show a non-blocking summary alert at the end of the import batch.
- **UI Layout:** Collapse Views + Document Types into Column 1 so the Preview/OCR/XMP viewer and Metadata Inspector sit side-by-side on widescreen displays.

---

## 9. Next Step: Implementation Milestones

1. **Milestone 1 — Core Foundation & XMP/PDF Engine:** SwiftUI/AppKit project scaffold, `Paper Trail Database.ptdb` SQLite/FTS5 schema (with parent/child conflict scanner), XMP RDF serializer + `qpdf` lossless `/Metadata` & `/EmbeddedFiles` wrapper.
2. **Milestone 2 — Ingestion, Smart OCR & Local AI:** Watch folder (`FSEvents`/file-stability check), Move/Copy import prompts, `ImageIO` + Vision `VNRecognizeTextRequest` searchable PDF builder, partial-text heuristic, and Apple Foundation Models `@Generable` classifier + correction memory.
3. **Milestone 3 — Widescreen Browser & Review UI:** 3-column Finder browser (Column 1 = Views + Document Types), `PDFView` / OCR Text / Raw XMP viewer with `Force OCR`, `Reset OCR`, `Export Original Signed PDF`, live Metadata Inspector, and end-of-batch duplicate summary alerts.
