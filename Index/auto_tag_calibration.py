"""Fit local tag scores and test them on films excluded from training."""

from dataclasses import dataclass

REGULARIZATION = 0.12
MIN_FILMS = 5
MAX_MARKED_FRAMES = 512
SHAPE_BANDWIDTH = 8


@dataclass
class Classifier:
    labels: list
    direction: object
    bias: object
    thresholds: object
    correct: int
    proposed: int
    basis: object = None

    def score(self, np, frames):
        if self.basis is not None:
            frames = np.exp(SHAPE_BANDWIDTH * (frames @ self.basis.T - 1))
        return frames @ self.direction + self.bias


def _thresholds(np, scores, truth, groups):
    cutoffs = np.full(truth.shape[1], np.inf)
    for label, (values, positives) in enumerate(zip(scores.T, truth.T)):
        order = np.argsort(-values, kind="stable")
        values = values[order]
        positives = positives[order]
        right = np.cumsum(positives)
        _, first = np.unique(groups[order][positives], return_index=True)
        new_film = np.zeros(len(order), dtype=bool)
        new_film[np.flatnonzero(positives)[first]] = True
        end_of_tie = np.r_[values[:-1] != values[1:], True]
        valid = end_of_tie & (right >= 4) & (np.cumsum(new_film) >= 3) & (5 * right >= 4 * np.arange(1, len(order) + 1))
        if valid.any():
            cutoffs[label] = values[np.flatnonzero(valid)[-1]]
    return cutoffs


def fit(np, frames, progress, *, shape=False, excluding=()):
    # Each case contains one actual decoded timestamp and all its manual marks.
    labels = sorted({name for _, _, names in frames for name in names}.difference(excluding))
    groups = np.array([film for film, _, _ in frames])
    films = np.unique(groups)
    if not labels or len(films) < MIN_FILMS:
        return None
    vectors = np.stack([vector for _, vector, _ in frames])
    truth = np.array([[label in names for label in labels] for _, _, names in frames])
    # A score cannot be calibrated from matching examples alone. Other
    # manually marked scenes provide independent comparisons.
    enough_films = np.array([len(np.unique(groups[positive])) >= MIN_FILMS
                             and len(np.unique(groups[~positive])) >= 3 for positive in truth.T])
    if not enough_films.any():
        return None
    truth = truth[:, enough_films]
    labels = [label for label, enough in zip(labels, enough_films) if enough]
    targets = truth.astype(np.float32)
    similarity = vectors @ vectors.T
    kernel = (np.exp(SHAPE_BANDWIDTH * (similarity - 1)) if shape else similarity) + 1

    def coefficients(indexes):
        matrix = kernel[np.ix_(indexes, indexes)]
        matrix[np.diag_indices_from(matrix)] += REGULARIZATION
        return np.linalg.solve(matrix, targets[indexes])

    def predict(train, test):
        return kernel[np.ix_(test, train)] @ coefficients(train)

    # Thresholds for each outer film are selected only from inner held-out
    # predictions on other films. Otherwise selecting a threshold can make
    # predictions on the validation film itself look artificially good.
    passes = (len(films) + 1) // 2
    total = len(films) + 2 * passes if shape else len(films)

    def cross_validate(blocks, completed=0):
        scores = np.zeros(truth.shape, dtype=np.float32)
        accepted = np.zeros_like(truth)
        for number, held in enumerate(blocks, 1):
            progress("shape_validation" if shape else "calibration", completed + number, total)
            outer = np.isin(groups, held)
            train = np.flatnonzero(~outer)
            test = np.flatnonzero(outer)
            inner = np.zeros((len(train), len(labels)), dtype=np.float32)
            inner_groups = groups[train]
            inside = np.unique(inner_groups)
            folds = np.array_split(inside, len(inside) if shape else min(5, len(inside)))
            for block in folds:
                left = np.isin(inner_groups, block)
                inner[left] = predict(train[~left], train[left])
            scores[test] = predict(train, test)
            accepted[test] = scores[test] >= _thresholds(np, inner, truth[train], inner_groups)
        correct = accepted & truth
        right = correct.sum(axis=0)
        proposed = accepted.sum(axis=0)
        distinct = np.array([len(np.unique(groups[column])) for column in correct.T])
        approved = (right >= 4) & (distinct >= 3) & (5 * right >= 4 * proposed)
        return scores, right, proposed, approved

    scores, correct_count, proposed_count, qualified = cross_validate(np.array_split(films, len(films)))
    if shape and qualified.any():
        # Recheck the feature on held-out pairs as well as single films.
        # Sparse labels should not pass only because of one favorable split.
        for index, seed in enumerate((7, 12)):
            pairs = np.array_split(np.random.default_rng(seed).permutation(films), passes)
            _, _, _, passed = cross_validate(pairs, completed=len(films) + index * passes)
            qualified &= passed
            if not qualified.any():
                return None
    thresholds = _thresholds(np, scores, truth, groups)
    qualified &= np.isfinite(thresholds)
    if not qualified.any():
        return None
    weights = coefficients(np.arange(len(groups)))[:, qualified]
    return Classifier([label for label, use in zip(labels, qualified) if use], weights if shape else vectors.T @ weights,
                      weights.sum(axis=0), thresholds[qualified],
                      int(correct_count[qualified].sum()), int(proposed_count[qualified].sum()),
                      basis=vectors if shape else None)
