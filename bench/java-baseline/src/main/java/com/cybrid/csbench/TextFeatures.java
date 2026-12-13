package com.cybrid.csbench;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * The same Chinese bigram/word BM25 and RRF used by lib/kb/text.aura and
 * lib/kb/rank.aura. Keeping the ranking identical makes the Java baseline a
 * fair comparison of runtime and architecture, not a different retrieval
 * algorithm.
 */
public final class TextFeatures {
    private TextFeatures() {}

    public static final class Term {
        final String term;
        final double weight;
        Term(String term, double weight) {
            this.term = term;
            this.weight = weight;
        }
    }

    public static final class Doc {
        final String docId;
        final int chunkIndex;
        final String title;
        final String body;
        final String category;
        final String text;
        Doc(String docId, int chunkIndex, String title, String body, String category) {
            this.docId = docId;
            this.chunkIndex = chunkIndex;
            this.title = title == null ? "" : title;
            this.body = body == null ? "" : body;
            this.category = category == null ? "" : category;
            this.text = this.title + "\n" + this.body;
        }
        String key() { return docId + "#" + chunkIndex; }
        String source() { return category.isEmpty() ? "kb" : category; }
    }

    public static final class Hit {
        String key;
        String docId = "";
        int chunkIndex;
        String title = "";
        String snippet = "";
        String source = "";
        double bm25Score;
        double vecScore;
        double score;
        Map<String, Object> toMap() {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("doc_id", docId);
            m.put("chunk_index", chunkIndex);
            m.put("title", title);
            m.put("snippet", snippet);
            m.put("source", source);
            m.put("bm25_score", bm25Score);
            m.put("vec_score", vecScore);
            m.put("score", score);
            return m;
        }
    }

    private static boolean cjk(int cp) {
        return (cp >= 19968 && cp <= 40959) || (cp >= 13312 && cp <= 19903);
    }

    private static boolean wordChar(int cp) {
        return (cp >= 48 && cp <= 57) || (cp >= 65 && cp <= 90) ||
                (cp >= 97 && cp <= 122) || cp == 45;
    }

    private static void add(List<Term> out, String term, double weight) {
        out.add(new Term(term, weight));
    }

    private static void cjkFeats(String run, List<Term> out) {
        int n = run.codePointCount(0, run.length());
        if (n == 0) return;
        for (int i = 0; i + 1 < n; i++) {
            int a = run.offsetByCodePoints(0, i);
            int b = run.offsetByCodePoints(0, i + 2);
            add(out, run.substring(a, b), 1.0);
        }
        if (n > 2 && n <= 12) add(out, run, 1.6);
        else if (n == 1) add(out, run, 0.4);
    }

    public static List<Term> features(String text) {
        List<Term> out = new ArrayList<>();
        if (text == null || text.isEmpty()) return out;
        int n = text.codePointCount(0, text.length());
        int i = 0;
        while (i < n) {
            int start = text.offsetByCodePoints(0, i);
            int cp = text.codePointAt(start);
            if (cjk(cp)) {
                int j = i;
                int end = start;
                while (j < n) {
                    int off = text.offsetByCodePoints(0, j);
                    int c = text.codePointAt(off);
                    if (!cjk(c)) break;
                    end = off + Character.charCount(c);
                    j++;
                }
                cjkFeats(text.substring(start, end), out);
                i = j;
            } else if (wordChar(cp)) {
                int j = i;
                int end = start;
                while (j < n) {
                    int off = text.offsetByCodePoints(0, j);
                    int c = text.codePointAt(off);
                    if (!wordChar(c)) break;
                    end = off + Character.charCount(c);
                    j++;
                }
                add(out, text.substring(start, end).toLowerCase(Locale.ROOT), 1.4);
                i = j;
            } else {
                i++;
            }
        }
        return out;
    }

    private static final class Prepared {
        final Doc doc;
        final Map<String, Integer> counts;
        final int dl;
        final List<String> terms;
        Prepared(Doc doc, Map<String, Integer> counts, int dl, List<String> terms) {
            this.doc = doc;
            this.counts = counts;
            this.dl = dl;
            this.terms = terms;
        }
    }

    private static Prepared prepare(Doc doc) {
        Map<String, Integer> counts = new HashMap<>();
        List<String> terms = new ArrayList<>();
        int n = 0;
        for (Term t : features(doc.text)) {
            n++;
            int prev = counts.getOrDefault(t.term, 0);
            counts.put(t.term, prev + 1);
            if (prev == 0) terms.add(t.term);
        }
        return new Prepared(doc, counts, n, terms);
    }

    private static double bm25One(List<String> terms, Map<String, Integer> counts, int dl,
                                  double avgdl, int nDocs, Map<String, Integer> df) {
        final double k1 = 1.2;
        final double b = 0.75;
        double score = 0.0;
        for (String term : terms) {
            int tf = counts.getOrDefault(term, 0);
            if (tf <= 0) continue;
            int dfi = df.getOrDefault(term, 0);
            double idf = Math.log(1.0 + ((nDocs - dfi + 0.5) / (dfi + 0.5)));
            double norm = k1 * (1.0 - b) + k1 * b * (dl / (avgdl > 0 ? avgdl : 1.0));
            score += idf * ((tf * (k1 + 1.0)) / (tf + norm));
        }
        return score;
    }

    public static List<Hit> bm25Rank(String query, List<Doc> docs, int topK) {
        List<String> terms = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (Term t : features(query == null ? "" : query)) {
            if (seen.add(t.term)) terms.add(t.term);
        }
        List<Hit> out = new ArrayList<>();
        if (terms.isEmpty() || docs.isEmpty()) return out;
        List<Prepared> prepared = new ArrayList<>();
        for (Doc d : docs) prepared.add(prepare(d));
        Map<String, Integer> df = new HashMap<>();
        int n = 0;
        long sum = 0;
        for (Prepared p : prepared) {
            n++;
            sum += p.dl;
            for (String t : p.terms) df.merge(t, 1, Integer::sum);
        }
        double avg = n == 0 ? 1.0 : (double) sum / n;
        for (Prepared p : prepared) {
            double score = bm25One(terms, p.counts, p.dl, avg, n, df);
            if (score > 0) {
                Hit h = new Hit();
                h.key = p.doc.key();
                h.docId = p.doc.docId;
                h.chunkIndex = p.doc.chunkIndex;
                h.title = p.doc.title;
                h.snippet = p.doc.body;
                h.source = p.doc.source();
                h.bm25Score = score;
                h.score = score;
                out.add(h);
            }
        }
        out.sort(scoreThenKey);
        return out.size() > topK ? new ArrayList<>(out.subList(0, Math.max(0, topK))) : out;
    }

    private static final Comparator<Hit> scoreThenKey = (a, b) -> {
        int c = Double.compare(b.score, a.score);
        return c != 0 ? c : a.key.compareTo(b.key);
    };

    public static Hit vecHit(String docId, int idx, String body, String title, String category, double dist) {
        Hit h = new Hit();
        h.key = docId + "#" + idx;
        h.docId = docId;
        h.chunkIndex = idx;
        h.title = title == null ? "" : title;
        h.snippet = body == null ? "" : body;
        h.source = category == null || category.isEmpty() ? "kb" : category;
        h.vecScore = Math.max(0.0, Math.min(1.0, 1.0 - dist));
        return h;
    }

    private static void addRanks(Map<String, Hit> table, List<String> keys, List<Hit> hits, boolean vector) {
        int rank = 1;
        for (Hit hit : hits) {
            if (hit.key == null) continue;
            Hit row = table.get(hit.key);
            if (row == null) {
                row = new Hit();
                row.key = hit.key;
                table.put(hit.key, row);
                keys.add(hit.key);
            }
            if (row.title.isEmpty()) row.title = hit.title;
            if (row.snippet.isEmpty()) row.snippet = hit.snippet;
            if (row.source.isEmpty()) row.source = hit.source;
            if (row.docId.isEmpty()) row.docId = hit.docId;
            if (vector) row.vecScore = hit.vecScore;
            else row.bm25Score = hit.bm25Score;
            row.score += 1.0 / (60.0 + rank);
            rank++;
        }
    }

    public static List<Hit> rrfFuse(List<Hit> bm25, List<Hit> vec, int topK) {
        Map<String, Hit> table = new HashMap<>();
        List<String> keys = new ArrayList<>();
        addRanks(table, keys, bm25, false);
        addRanks(table, keys, vec, true);
        List<Hit> ranked = new ArrayList<>();
        for (String k : keys) ranked.add(table.get(k));
        ranked.sort(scoreThenKey);
        if (ranked.isEmpty()) return ranked;
        double best = ranked.get(0).score;
        List<Hit> kept = new ArrayList<>();
        for (Hit h : ranked) {
            if (h.bm25Score > 0 || h.score >= best * 0.62) kept.add(h);
        }
        return kept.size() > topK ? new ArrayList<>(kept.subList(0, Math.max(0, topK))) : kept;
    }
}
