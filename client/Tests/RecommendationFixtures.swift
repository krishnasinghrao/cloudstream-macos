import Foundation
@testable import CloudStream

/// A small catalogue of well-known titles, so the recommender is judged on
/// films a person can check by eye instead of on random numbers.
enum RecommendationFixtures {
    /// name | type | year | minutes | score | genres | people | plot
    private static let lines = """
    Blade Runner|Movie|1982|117|81|Sci-Fi, Thriller|Harrison Ford, Rutger Hauer, Sean Young|A burnt-out detective hunts four replicants, bioengineered androids hiding in a rainy dystopian Los Angeles.
    Blade Runner 2049|Movie|2017|164|80|Science Fiction, Drama|Ryan Gosling, Harrison Ford, Ana de Armas|A replicant detective uncovers a secret about androids that could end society and seeks a missing blade runner.
    Arrival|Movie|2016|116|79|Science Fiction, Drama|Amy Adams, Jeremy Renner|A linguist deciphers the language of aliens whose spaceships hover above Earth.
    Interstellar|Movie|2014|169|86|Sci-Fi, Adventure, Drama|Matthew McConaughey, Anne Hathaway|Astronauts travel through a wormhole in space to find a planet where humanity can survive.
    Ex Machina|Movie|2014|108|77|Science Fiction, Drama, Thriller|Alicia Vikander, Domhnall Gleeson, Oscar Isaac|A programmer tests the consciousness of a humanoid android built by a reclusive inventor.
    The Matrix|Movie|1999|136|87|Action, Sci-Fi|Keanu Reeves, Laurence Fishburne|A hacker discovers reality is a simulation run by machines and joins a rebellion.
    Dune|Movie|2021|155|80|Science Fiction, Adventure|Timothee Chalamet, Zendaya, Oscar Isaac|A noble heir on a desert planet is hunted for its precious spice and joins the native warriors.
    Dune: Part Two|Movie|2024|166|85|Science Fiction, Adventure|Timothee Chalamet, Zendaya|The heir unites with desert warriors to seek revenge against the empire that destroyed his house.
    The Martian|Movie|2015|144|80|Science Fiction, Adventure|Matt Damon, Jessica Chastain|An astronaut stranded on Mars grows food and signals Earth to survive.
    Gravity|Movie|2013|91|77|Science Fiction, Thriller|Sandra Bullock, George Clooney|Two astronauts drift in space after debris destroys their shuttle.
    Moon|Movie|2009|97|78|Science Fiction, Drama|Sam Rockwell|A lone astronaut mining the moon meets his own clone near the end of his contract.
    Annihilation|Movie|2018|115|68|Science Fiction, Horror|Natalie Portman, Oscar Isaac|A biologist enters a quarantined zone where alien forces mutate nature.
    Alien|Movie|1979|117|85|Horror, Science Fiction|Sigourney Weaver, John Hurt|The crew of a spaceship is stalked by a deadly alien creature.
    Children of Men|Movie|2006|109|79|Science Fiction, Thriller|Clive Owen, Julianne Moore|In a dystopian future of infertility a bureaucrat protects a pregnant refugee.
    District 9|Movie|2009|112|79|Science Fiction, Action|Sharlto Copley|Stranded aliens live in a slum in Johannesburg until an agent is exposed to their biotechnology.
    The Expanse|TvSeries|2015|45|85|Sci-Fi & Fantasy, Drama, Mystery|Steven Strait, Dominique Tipper|A detective and a spaceship crew unravel a conspiracy between Earth, Mars and the asteroid belt.
    Westworld|TvSeries|2016|60|85|Sci-Fi, Western, Drama|Evan Rachel Wood, Jeffrey Wright|Androids in a futuristic theme park awaken to consciousness.
    Severance|TvSeries|2022|50|87|Science Fiction, Drama, Mystery|Adam Scott, Britt Lower|Office workers have their memories surgically divided between work and home.
    Black Mirror|TvSeries|2011|60|87|Sci-Fi & Fantasy, Thriller|Daniel Lapaine|Dystopian tales of technology and its consequences.
    Foundation|TvSeries|2021|60|75|Science Fiction, Drama|Jared Harris, Lee Pace|Exiles try to rebuild civilization amid the fall of a galactic empire.
    Notting Hill|Movie|1999|124|72|Romance, Comedy|Julia Roberts, Hugh Grant|A London bookseller falls in love with a famous actress.
    Love Actually|Movie|2003|135|76|Romantic Comedy, Drama|Hugh Grant, Keira Knightley, Emma Thompson|Eight London couples deal with love and romance in the weeks before Christmas.
    Pretty Woman|Movie|1990|119|71|Romance, Comedy|Julia Roberts, Richard Gere|A businessman hires an escort for a week and falls in love.
    When Harry Met Sally|Movie|1989|96|77|Romance, Comedy|Meg Ryan, Billy Crystal|Two acquaintances in New York wonder whether sex ruins friendship and slowly fall in love.
    You've Got Mail|Movie|1998|119|67|Romance, Comedy|Meg Ryan, Tom Hanks|Two rival booksellers fall in love over anonymous email.
    Sleepless in Seattle|Movie|1993|105|68|Romance, Comedy, Drama|Meg Ryan, Tom Hanks|A widower's son calls a radio show and a reporter falls in love with the voice she hears.
    Crazy Rich Asians|Movie|2018|120|69|Romance, Comedy|Constance Wu, Henry Golding|A professor meets her boyfriend's wealthy family at a Singapore wedding.
    The Proposal|Movie|2009|108|67|Romance, Comedy|Sandra Bullock, Ryan Reynolds|A pushy boss forces her assistant to marry her to avoid deportation.
    10 Things I Hate About You|Movie|1999|97|73|Romance, Comedy|Heath Ledger, Julia Stiles|A new student pays a rebel to romance a sharp-tongued girl before the prom.
    About Time|Movie|2013|123|78|Romance, Comedy, Fantasy|Domhnall Gleeson, Rachel McAdams|A young man who can travel in time tries to win the love of his dreams.
    Bridget Jones's Diary|Movie|2001|97|67|Romance, Comedy|Renee Zellweger, Hugh Grant, Colin Firth|A single London woman keeps a diary of love, weight and bad dates.
    Pride & Prejudice|Movie|2005|129|78|Romance, Drama|Keira Knightley, Matthew Macfadyen|A spirited woman and a proud gentleman overcome class and misjudgment to marry.
    La La Land|Movie|2016|128|80|Romance, Music, Drama|Ryan Gosling, Emma Stone|A pianist and an actress fall in love in Los Angeles while chasing their dreams.
    The Conjuring|Movie|2013|112|75|Horror, Thriller|Vera Farmiga, Patrick Wilson|Paranormal investigators help a family haunted by a demonic presence in their farmhouse.
    Hereditary|Movie|2018|127|73|Horror, Drama|Toni Collette, Alex Wolff|A grieving family is haunted by sinister secrets and a demonic cult.
    The Exorcist|Movie|1973|122|81|Horror|Ellen Burstyn, Linda Blair|A mother calls two priests when her daughter is possessed by a demonic entity.
    It|Movie|2017|135|73|Horror|Bill Skarsgard, Finn Wolfhard|Bullied children confront a shapeshifting clown that preys on their town.
    A Quiet Place|Movie|2018|90|75|Horror, Science Fiction|Emily Blunt, John Krasinski|A family must live in silence to hide from creatures that hunt by sound.
    Get Out|Movie|2017|104|77|Horror, Mystery, Thriller|Daniel Kaluuya, Allison Williams|A Black photographer finds a sinister secret at his girlfriend's family estate.
    Insidious|Movie|2010|103|68|Horror, Thriller|Patrick Wilson, Rose Byrne|Parents try to save a comatose child from demonic spirits that haunt their house.
    The Babadook|Movie|2014|94|68|Horror, Drama|Essie Davis|A widow and her son are haunted by a creature from a picture book.
    Midsommar|Movie|2019|147|71|Horror, Mystery|Florence Pugh, Jack Reynor|A couple visits a Swedish festival that becomes a violent pagan cult ritual.
    The Haunting of Hill House|TvSeries|2018|55|86|Horror, Drama, Mystery|Michiel Huisman, Victoria Pedretti|Siblings are haunted by memories of the house they grew up in.
    The Ring|Movie|2002|115|71|Horror, Mystery|Naomi Watts|A journalist investigates a cursed videotape that kills viewers in seven days.
    Sinister|Movie|2012|110|68|Horror, Mystery|Ethan Hawke|A crime writer finds home movies that reveal a demonic killer haunting his house.
    Spirited Away|AnimeMovie|2001|125|86|Animation, Fantasy, Family|Rumi Hiiragi, Miyu Irino|A girl works in a bathhouse of spirits to free her parents turned into pigs.
    Princess Mononoke|AnimeMovie|1997|134|84|Animation, Fantasy, Adventure|Yoji Matsuda, Yuriko Ishida|A cursed prince is caught in a war between forest spirits and a mining town.
    Your Name|AnimeMovie|2016|106|84|Animation, Romance, Fantasy|Ryunosuke Kamiki|Two teenagers swap bodies across space and time and search for each other.
    Akira|AnimeMovie|1988|124|80|Animation, Science Fiction, Action|Mitsuo Iwata|A biker gang member gains telekinetic power in dystopian Neo-Tokyo.
    Ghost in the Shell|AnimeMovie|1995|83|79|Animation, Science Fiction|Atsuko Tanaka|A cyborg policewoman hunts a hacker who can control minds.
    Attack on Titan|Anime|2013|24|90|Animation, Action, Dark Fantasy|Yuki Kaji, Yui Ishikawa|Humanity fights giant titans behind enormous walls.
    Fullmetal Alchemist: Brotherhood|Anime|2009|24|91|Animation, Action, Fantasy|Romi Park, Rie Kugimiya|Two alchemist brothers search for a stone to restore their bodies.
    Death Note|Anime|2006|23|89|Animation, Mystery, Thriller|Mamoru Miyano|A student kills criminals with a supernatural notebook while a detective hunts him.
    Cowboy Bebop|Anime|1998|24|89|Animation, Science Fiction, Action|Koichi Yamadera|Bounty hunters drift through space aboard a spaceship called Bebop.
    Demon Slayer|Anime|2019|24|86|Animation, Action, Fantasy|Natsuki Hanae|A boy becomes a demon slayer to avenge his family and cure his sister.
    Jujutsu Kaisen|Anime|2020|24|86|Animation, Action, Fantasy|Junya Enoki|A student swallows a cursed finger and joins sorcerers to fight curses.
    Steins;Gate|Anime|2011|24|88|Animation, Science Fiction, Thriller|Mamoru Miyano|A self-styled mad scientist sends messages through time and faces the consequences.
    Mob Psycho 100|Anime|2016|24|86|Animation, Action, Comedy|Setsuo Ito|A psychic boy tries to live a normal life while keeping his emotions in check.
    The Godfather|Movie|1972|175|92|Crime, Drama|Marlon Brando, Al Pacino|The aging patriarch of a mafia dynasty hands control to his reluctant son.
    Goodfellas|Movie|1990|145|87|Crime, Drama, Biography|Ray Liotta, Robert De Niro, Joe Pesci|The rise and fall of a mafia mobster over three decades.
    Heat|Movie|1995|170|83|Crime, Action, Drama|Al Pacino, Robert De Niro|A detective closes in on a crew of professional thieves planning a heist in Los Angeles.
    The Departed|Movie|2006|151|85|Crime, Thriller, Drama|Leonardo DiCaprio, Matt Damon, Jack Nicholson|An undercover cop and a mole in the police hunt each other within Boston's mafia.
    Casino|Movie|1995|178|82|Crime, Drama|Robert De Niro, Joe Pesci, Sharon Stone|Greed and betrayal between mafia friends running a Las Vegas casino.
    Breaking Bad|TvSeries|2008|47|95|Crime, Drama, Thriller|Bryan Cranston, Aaron Paul|A chemistry teacher with cancer cooks meth with a former student.
    Better Call Saul|TvSeries|2015|46|90|Crime, Drama|Bob Odenkirk, Rhea Seehorn|A small-time lawyer transforms into a criminal attorney.
    The Sopranos|TvSeries|1999|55|92|Crime, Drama|James Gandolfini, Edie Falco|A mafia boss balances family and crime with the help of a therapist.
    Narcos|TvSeries|2015|50|88|Crime, Drama, Biography|Wagner Moura, Pedro Pascal|Agents hunt the drug lord Pablo Escobar in Colombia.
    Ozark|TvSeries|2017|60|85|Crime, Drama, Thriller|Jason Bateman, Laura Linney|A financial planner launders money for a drug cartel in the Ozarks.
    Peaky Blinders|TvSeries|2013|58|88|Crime, Drama, History|Cillian Murphy, Paul Anderson|A gangster family runs Birmingham after the First World War.
    Se7en|Movie|1995|127|86|Crime, Mystery, Thriller|Brad Pitt, Morgan Freeman|Two detectives hunt a serial killer who uses the seven deadly sins.
    Zodiac|Movie|2007|157|77|Crime, Mystery, Thriller|Jake Gyllenhaal, Robert Downey Jr.|A cartoonist becomes obsessed with tracking down the Zodiac serial killer.
    Mad Max: Fury Road|Movie|2015|120|81|Action, Adventure, Science Fiction|Tom Hardy, Charlize Theron|A woman rebels against a tyrant in a desert wasteland chase.
    John Wick|Movie|2014|101|74|Action, Thriller, Crime|Keanu Reeves, Willem Dafoe|A retired hitman hunts the gangsters who killed his dog.
    John Wick: Chapter 2|Movie|2017|122|74|Action, Thriller, Crime|Keanu Reeves, Laurence Fishburne|The hitman returns to pay a debt to an Italian crime lord.
    John Wick 4|Movie|2023|169|77|Action, Thriller, Crime|Keanu Reeves, Donnie Yen|The hitman fights his way to freedom against the High Table.
    Die Hard|Movie|1988|132|82|Action, Thriller|Bruce Willis, Alan Rickman|A New York cop fights terrorists in a Los Angeles skyscraper on Christmas Eve.
    Mission: Impossible - Fallout|Movie|2018|147|77|Action, Adventure|Tom Cruise, Henry Cavill|A spy and his team race to stop a nuclear attack.
    Gladiator|Movie|2000|155|85|Action, Drama, History|Russell Crowe, Joaquin Phoenix|A betrayed Roman general seeks revenge as a gladiator.
    Planet Earth|Documentary|2006|50|94|Documentary, Nature|David Attenborough|A portrait of Earth's wildlife and habitats.
    Blue Planet II|Documentary|2017|50|93|Documentary, Nature|David Attenborough|Life in the oceans of our planet.
    Our Planet|Documentary|2019|50|92|Documentary, Nature|David Attenborough|The impact of climate change on wildlife habitats.
    Free Solo|Movie|2018|100|81|Documentary, Sport|Alex Honnold|A climber attempts El Capitan without ropes.
    Toy Story|Movie|1995|81|83|Animation, Family, Comedy|Tom Hanks, Tim Allen|A cowboy doll is jealous when a spaceman toy becomes the favourite.
    Finding Nemo|Movie|2003|100|82|Animation, Family, Adventure|Albert Brooks, Ellen DeGeneres|A clownfish crosses the ocean to find his captured son.
    Up|Movie|2009|96|83|Animation, Family, Adventure|Ed Asner|A widower ties balloons to his house and flies to South America with a boy scout.
    Coco|Movie|2017|105|84|Animation, Family, Music|Anthony Gonzalez|A boy enters the Land of the Dead to find his musician ancestor.
    Paddington 2|Movie|2017|104|78|Family, Comedy, Adventure|Hugh Grant, Ben Whishaw|A bear is framed for stealing a pop-up book.
    Friends|TvSeries|1994|22|89|Comedy, Romance|Jennifer Aniston, Matthew Perry|Six friends navigate love and work in New York.
    The Office|TvSeries|2005|22|89|Comedy|Steve Carell, Rainn Wilson|A mockumentary about the daily life of office employees.
    Parks and Recreation|TvSeries|2009|22|86|Comedy|Amy Poehler, Nick Offerman|A small-town bureaucrat pursues her projects in Indiana.
    Brooklyn Nine-Nine|TvSeries|2013|22|84|Comedy, Crime|Andy Samberg, Andre Braugher|A talented immature detective clashes with his new captain in a Brooklyn precinct.
    Superbad|Movie|2007|113|76|Comedy|Jonah Hill, Michael Cera|Two teenagers try to buy alcohol for a party.
    Step Brothers|Movie|2008|98|69|Comedy|Will Ferrell, John C. Reilly|Two middle-aged men become stepbrothers.
    """

    static let now = Date(timeIntervalSince1970: 1_798_000_000) // 22 Dec 2026, a Tuesday

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    static func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    /// The catalogue as untouched titles: known, openable, nothing done with them.
    static let catalogue: [RecommendationTitle] = lines.split(separator: "\n").map { line in
        let parts = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        var title = RecommendationTitle(id: parts[0], name: parts[0], mediaType: parts[1])
        title.sources = [.init(id: parts[0], providerName: "P", providerID: "p", url: "u/" + parts[0])]
        title.year = Int(parts[2])
        title.runtimeMinutes = Int(parts[3])
        title.score = Int(parts[4])
        title.genres = parts[5].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        title.people = parts[6].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        title.plot = parts[7]
        title.posterURL = "https://img.example/" + parts[0]
        return title
    }

    /// The catalogue with `edit` applied to the named titles; only titles
    /// `edit` or `saved` touched are in the library.
    static func library(planned: [String] = [], watched: [String] = [],
                        _ edit: (inout RecommendationTitle) -> Void = { _ in }) -> [RecommendationTitle] {
        let planned = Set(planned), watched = Set(watched)
        return catalogue.compactMap { title in
            guard planned.contains(title.name) || watched.contains(title.name) else { return nil }
            var title = title
            title.savedAt = ago(100)
            if watched.contains(title.name) {
                title.status = .completed
                title.lastActivity = ago(40)
                if title.isFilm { title.filmWatched = true } else { title.watchedEpisodes = 20 }
            } else {
                title.status = .planToWatch
                title.lastActivity = ago(100)
            }
            edit(&title)
            return title
        }
    }

    static func names(withGenre genre: String) -> [String] {
        catalogue.filter { GenreNames.normalized($0.genres).contains(genre) }.map(\.name)
    }

    static func engine(_ titles: [RecommendationTitle], at date: Date = now, continuing: Set<String> = [],
                       plays: [ViewingHabits.Play] = []) -> RecommendationEngine {
        RecommendationEngine(model: TasteModel(titles: titles, now: date), habits: ViewingHabits(plays: plays, calendar: calendar),
                             calendar: calendar, continuing: continuing)
    }
}
