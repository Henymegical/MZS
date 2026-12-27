export function visitVersion(visit) {
  if (!visit) return null;
  return { date: visit.visited_on, count: Number(visit.visit_count) || 1, note: visit.note || '' };
}

export async function saveVisit(client, restaurantId, change) {
  const { data, error } = await client.rpc('mzs_save_visit', {
    p_restaurant_id: restaurantId,
    p_operation_id: change.operationId,
    p_visited_on: change.visitedOn,
    p_visit_count: change.visitCount,
    p_note: change.note || '',
    p_visit_day: change.visitDay || change.visitedOn,
    p_add_only: Boolean(change.addOnly),
    p_expected: change.expected ?? null,
    p_scores: change.scores || null,
    p_clear_rating: Boolean(change.clearRating)
  });
  if (error?.code === 'PGRST202') {
    throw new Error('Для сохранения посещений нужно установить миграцию v33.');
  }
  if (error) throw error;
  return data === true;
}

export async function deleteVisit(client, restaurantId, unsave = false) {
  const { error } = await client.rpc('mzs_delete_visit', {
    p_restaurant_id: restaurantId, p_unsave: unsave
  });
  if (error) throw error;
}

export function datedVisits(visits, days) {
  const recorded = new Set(days.map(row => row.restaurant_id + ':' + row.user_id));
  const confirmedFirstVisits = visits.filter(row =>
    row.visited_on && !recorded.has(row.restaurant_id + ':' + row.user_id)
  ).map(row => ({ ...row, visit_count: 1 }));
  return [...days, ...confirmedFirstVisits];
}

export function dateKey(date) {
  return [date.getFullYear(), String(date.getMonth() + 1).padStart(2, '0'),
    String(date.getDate()).padStart(2, '0')].join('-');
}

export function visitHistoryRoute(visits, restaurants) {
  const coordinates = new Map();
  for (const { id, lng, lat } of restaurants) {
    if (lng == null || lat == null || lng === '' || lat === '') continue;
    if (Number.isFinite(Number(lng)) && Math.abs(Number(lng)) <= 180 &&
        Number.isFinite(Number(lat)) && Math.abs(Number(lat)) <= 90) {
      coordinates.set(id, [Number(lng), Number(lat)]);
    }
  }

  const features = [];
  const traversals = new Map();
  let previous;
  for (const { restaurant_id: id } of visits) {
    const point = coordinates.get(id);
    if (!point) continue;
    if (previous && previous.id !== id && (previous.point[0] !== point[0] || previous.point[1] !== point[1])) {
      const forward = previous.id < id;
      const key = JSON.stringify(forward ? [previous.id, id] : [id, previous.id]);
      const seen = traversals.get(key) || 0;
      traversals.set(key, seen + 1);
      // Draw the same leg in separate lanes, including when traversed in reverse.
      const lane = Math.min(3, Math.ceil(seen / 2)) * (seen % 2 ? 1 : -1);
      features.push({
        type: 'Feature',
        geometry: { type: 'LineString', coordinates: [previous.point, point] },
        properties: { offset: seen === 0 ? 0 : lane * (forward ? 3 : -3) }
      });
    }
    previous = { id, point };
  }
  return { type: 'FeatureCollection', features };
}
