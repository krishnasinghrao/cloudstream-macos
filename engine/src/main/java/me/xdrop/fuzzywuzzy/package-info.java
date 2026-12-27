/**
 * Text matching for extensions, under the class and method names they are
 * compiled against. The Android app ships a library with these names; its
 * licence (GPL 2 only) doesn't fit this app's, so this is CloudStream's own
 * code. It was written from the public signatures, public descriptions of the
 * scores, and the results the old library gives. None of its source was used:
 * keep it that way, and see docs/adr/0034-own-text-matching.md.
 *
 * <p>Nothing in the engine calls these classes. Their names, descriptors and
 * results are an interface: {@code TextMatchingTest} holds recorded results.
 */
package me.xdrop.fuzzywuzzy;
