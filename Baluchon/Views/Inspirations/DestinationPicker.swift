import CoreLocation
import SwiftUI

/// Choix d'une destination parmi tous les pays du monde, avec recherche.
/// Si rien ne correspond (une île, une ville…), on cherche sur la carte pour trouver le pays.
struct DestinationPicker: View {
    var title = "Classer dans…"
    var onPick: (Destination) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var isSearchingMap = false
    @State private var mapResult: (place: String, destination: Destination)?
    @State private var mapFailed = false

    private var normalizedQuery: String { TextNormalizer.normalize(query).trimmingCharacters(in: .whitespaces) }

    private var matches: [Destination] {
        guard !normalizedQuery.isEmpty else { return [] }
        return DestinationCatalog.everything.filter { destination in
            ([destination.name] + destination.keywords + destination.cities.flatMap { [$0.name] + $0.aliases })
                .contains { TextNormalizer.normalize($0).contains(normalizedQuery) }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if normalizedQuery.isEmpty {
                    Section {
                        ForEach(DestinationCatalog.all) { row($0) }
                    } header: {
                        SectionLabel("Fiches détaillées")
                    }
                    Section {
                        ForEach(WorldCountries.all) { row($0) }
                    } header: {
                        SectionLabel("Tous les pays")
                    }
                } else {
                    if !matches.isEmpty {
                        Section {
                            ForEach(matches) { row($0) }
                        }
                    }
                    Section {
                        if let mapResult {
                            Button {
                                pick(mapResult.destination)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(mapResult.place) → \(mapResult.destination.name)")
                                        .font(.display(16, weight: .medium)).foregroundStyle(Theme.ink)
                                    Text("TROUVÉ SUR LA CARTE").font(.ticket(10, weight: .bold)).foregroundStyle(Theme.sea)
                                }
                            }
                            .cardRow()
                        } else {
                            Button {
                                Task { await searchMap() }
                            } label: {
                                HStack {
                                    Text("Chercher « \(query) » sur la carte")
                                        .font(.display(16)).foregroundStyle(Theme.ink)
                                    Spacer()
                                    if isSearchingMap { ProgressView() }
                                }
                            }
                            .disabled(isSearchingMap)
                            .cardRow()
                        }
                        if mapFailed {
                            Text("Rien trouvé (ou pas de connexion). Essaie avec le nom du pays.")
                                .font(.footnote).foregroundStyle(Theme.inkSoft)
                        }
                    } header: {
                        SectionLabel(matches.isEmpty ? "Pas de pays à ce nom" : "Une île, une ville, un lieu ?")
                    }
                }
            }
            .paperBackground()
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Pays, île, ville…")
            .onChange(of: query) { _, _ in
                mapResult = nil
                mapFailed = false
            }
            .onSubmit(of: .search) {
                if matches.isEmpty { Task { await searchMap() } }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } }
            }
        }
    }

    private func row(_ destination: Destination) -> some View {
        Button {
            pick(destination)
        } label: {
            HStack(spacing: 12) {
                Text(DestinationStyle.code(for: destination.key))
                    .font(.ticket(12, weight: .bold))
                    .foregroundStyle(DestinationStyle.color(for: destination.key))
                    .frame(width: 40, alignment: .leading)
                Text(destination.name).font(.display(17)).foregroundStyle(Theme.ink)
                Spacer()
                if destination.isCurated {
                    InkTag(text: "Fiche", color: Theme.sea)
                }
            }
        }
        .cardRow()
    }

    private func pick(_ destination: Destination) {
        onPick(destination)
        dismiss()
    }

    private func searchMap() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        isSearchingMap = true
        defer { isSearchingMap = false }
        if let hit = await PlaceGeocoder.search(text),
           let destination = DestinationCatalog.destination(for: hit.destinationKey) {
            mapResult = (hit.name, destination)
        } else {
            mapFailed = true
        }
    }
}
