A Java project across two packages: an interface in one file and the class
satisfying it in another, a static utility class with a constant, two
classes that refer to each other (an import cycle: one Tuck module), a class
inheriting from a class of the other package (its methods copied in), and a
`Main` that uses them all. Translated with `--project` (tuck_project.nim).
