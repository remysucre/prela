#!/usr/bin/env raku
# Code from "I'm Tearing You Apart, SQL!"
# Run with: raku prela.pl
use v6;

my \Movie   = [(646, 646), (478, 478)];
my \title   = [(646, "The Room"), (478, "Troll 2")];
my \year    = [(646, 2003), (478, 1990)];
my \keyword = [(646, "romance"), (478, "goblins")];
my \company = [(646, 1), (478, 2)];

my \Company = [(1, 1), (2, 2)];
my \name    = [(1, "Wiseau-Films"), (2, "Filmirage")];
my \country = [(1, "US"), (2, "IT")];

sub infix:<SELECT>(@r, @s)
    is looser(&infix:<max>) is assoc<left> {
    [do for @r X @s -> (($x, $y), ($k, $z)) {
        ($x, $z) if $k eqv $y }]}

sub infix:<AND>(@r, @s)
    is equiv(&infix:<max>) is assoc<left> {
    [do for @r X @s -> (($x, $y), ($k, $z)) {
        ($x, ($y, $z)) if $k eqv $x }]}

multi sub infix:<==>(@r, Str $v) { [@r.grep: *[1] eq $v] }
multi sub infix:<< > >>(@r, Int $v) { [@r.grep: *[1] > $v] }

sub infix:<WHERE>(@r, @s)
    is equiv(&infix:<SELECT>) is assoc<left> {
    [@r.grep: -> ($x, $y) { @s.first(*[0] eqv $y) }]}

multi sub infix:<·>(@r, @s) { @r SELECT @s }

sub show(@r) { say @r.map(*.raku.subst('$(', '(', :g)).join(', ') }

show(Movie SELECT title);
# (646, "The Room"), (478, "Troll 2")

show(Movie SELECT title AND year);
# (646, ("The Room", 2003)),
# (478, ("Troll 2",  1990))

show(Movie WHERE year > 2000 SELECT title);
# (646, "The Room")

show(Movie WHERE keyword == "romance" AND year > 2000
          SELECT title AND year);
# (646, ("The Room", 2003))

show(Movie WHERE keyword == "romance"
          SELECT title AND year > 2000);
# (646, ("The Room", 2003))

show(Movie SELECT company SELECT name);
# (646, "Wiseau-Films"), (478, "Filmirage")

show(Movie WHERE company·country == "US"
             AND keyword == "romance"
          SELECT title AND company·name);
# (646, ("The Room", "Wiseau-Films"))

show(Movie WHERE keyword == "romance"
          SELECT title AND (company WHERE country == "US"
                                   SELECT name));
