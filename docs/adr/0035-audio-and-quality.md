# ADR-0035: sound and quality are read from a link's name, and chosen apart

**Status:** Withdrawn. 2026-12-27. Built, tried on real sources, and taken out
again before a release. The app chooses and lists links as in 1.7.0.

## Context

Some sources offer one link for each language, quality and format, thirty and
more for one episode. A link's language stands only in its name. The first link
to arrive starts, and one better link may replace it within three seconds. So a
480p link in another language can play although a better one follows, and every
language is a row of its own under Quality & Sources.

## What was tried

The app read language and quality from the name, put the wanted language before
the quality, held a poor first picture back for up to three seconds, let a better
link take over in the first 20 seconds, and gave languages and qualities menus of
their own.

## Why it was taken out

On real sources streams were slow, and the choice of links and the menus didn't
work well. All tests had passed: they play from servers of our own, which answer
at once, give each link the same speed and name their links as we expected.

The log of those starts hasn't been read, so the causes are not proven. By the code,
these could slow a real source down:

- up to two changes of link before the first picture, each one more request to a
  site that may count them;
- a second whole stream beside the first in the first 20 seconds;
- the highest quality in the wanted language came before the sources that had
  proven fast for the show;
- on a slow line, the player could only step down or change source within the
  same language.

## For the next attempt

- Start from logs of real starts, not from test servers.
- One small step at a time, each tried on real sources before the next.
- Speed first: a choice may never cost the source that already plays its line.
