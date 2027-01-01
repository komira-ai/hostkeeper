# =============================================================================
# trusted_match.mojo -- which GitHub Actions runs may set the desired version of a package: the matching of a verified token to the
# trusted publishers a package holds.
# =============================================================================
#
# The port of the matching of crates/hostkeeper-coordinator/src/trusted_publishers.rs: `rank`, `TrustedPublisher::admits`,
# `broken` and `starts`, `import` (`import_allow_list` here: the entries an allow-list file stands for, per package), and
# `Coordinator::publishers_of`, `judge_publishers` and `publisher_admits` (the data type is the store's, trusted_publishers.mojo).
#
# A package's entries are the state's own once it holds any (`Some`, empty or not), else those the allow-list file stands for. A CI
# call sets a package only when its verified claims match one of that package's entries (`publisher_admits`); a token that matches
# no entry of any package is refused (`judge_run`, which the verifier asks through `PublisherJudge`, the port of
# `judge_publishers`), before its `jti` is spent, with the rule broken by the entry that got furthest (its repository when there
# is no entry at all).
#
# The operator calls `Services.ListTrustedPublishers`, `PutTrustedPublisher` and `RemoveTrustedPublisher`, and the checks of their
# fields (`publisher_of`, `publisher_listed`), are not ported here.
# =============================================================================

from hostkeeper_oidc import AllowList, OidcConfig, Refusal, RunJudge, Verified

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher

from hostkeeper_coordinator_groups.coordinator import Coordinator


def rank(rule: Int) -> Int:
    """How far a rule is down the order of `broken`."""
    if rule == Refusal.REPOSITORY:
        return 0
    if rule == Refusal.WORKFLOW:
        return 1
    if rule == Refusal.REF:
        return 2
    return 3


def _matches(want: String, got: Optional[String]) -> Bool:
    return want == "" or (Bool(got) and got.value() == want)


def _starts(publisher: TrustedPublisher, workflow_ref: Optional[String]) -> Bool:
    """Whether the token's `workflow_ref` (`owner/name/<file>@<ref>`) names this entry's workflow file in this entry's repository;
    an entry with no workflow file (an imported one) admits any."""
    if publisher.workflow == "":
        return True
    if not workflow_ref:
        return False
    var text = workflow_ref.value()
    var at = text.find("@").or_else(-1)
    if at < 0:
        return False
    return String(text[byte=:at]) == String(publisher.repository, "/", publisher.workflow)


def broken(publisher: TrustedPublisher, who: Verified) -> Optional[Int]:
    """The first rule of the entry the run `who` breaks, in the order of `Refusal`: the repository (or its id), the workflow (the
    file or the reusable ones), the ref, the environment; none when the entry admits it."""
    if not (
        _matches(publisher.repository, who.repository) and _matches(publisher.repository_id, Optional[String](who.repository_id))
    ):
        return Optional[Int](Refusal.REPOSITORY)
    var called = len(publisher.called_workflows) == 0
    for i in range(len(publisher.called_workflows)):
        if publisher.called_workflows[i] == who.job_workflow_ref:
            called = True
    if not (_starts(publisher, who.workflow_ref) and called):
        return Optional[Int](Refusal.WORKFLOW)
    if not _matches(publisher.git_ref, who.git_ref):
        return Optional[Int](Refusal.REF)
    if not _matches(publisher.environment, who.environment):
        return Optional[Int](Refusal.ENVIRONMENT)
    return Optional[Int]()


def admits(publisher: TrustedPublisher, who: Verified) -> Bool:
    """Whether the run `who` is this publisher's: every claim the entry names equals the token's."""
    return not broken(publisher, who)


def _same_run(a: TrustedPublisher, b: TrustedPublisher) -> Bool:
    """The same entry as the four fields name it, the pins of an import aside."""
    return (
        a.repository == b.repository and a.workflow == b.workflow and a.git_ref == b.git_ref and a.environment == b.environment
    )


def _either(list: List[String]) -> List[String]:
    """`list`, or one empty value (not matched) when it is empty."""
    if len(list) == 0:
        return [String()]
    return list.copy()


def _named(entry: OidcConfig, legacy: Optional[String]) -> List[String]:
    if entry.services:
        return entry.services.value().copy()
    var out = List[String]()
    if legacy:
        out.append(legacy.value().copy())
    return out^


def _publishers_of_entry(entry: OidcConfig) -> List[TrustedPublisher]:
    var refs = _either(entry.refs)
    var environments = _either(entry.environments)
    var made = List[TrustedPublisher]()
    for i in range(len(refs)):
        for j in range(len(environments)):
            var one = TrustedPublisher()
            if entry.repository:
                one.repository = entry.repository.value().copy()
            one.git_ref = refs[i].copy()
            one.environment = environments[j].copy()
            one.repository_id = entry.repository_id.copy()
            one.called_workflows = entry.job_workflow_refs.copy()
            one.host_groups = entry.host_groups.copy()
            made.append(one^)
    return made^


def import_allow_list(list: AllowList, legacy: Optional[String]) -> OrderedMap[List[TrustedPublisher]]:
    """The entries the allow-list `list` stands for, per package: for each entry, each package it names (`legacy` when it names
    none), each of its `refs` (none: the ref is not matched) and each of its `environments` (none: not matched), one publisher
    that keeps the entry's repository, repository id, `job_workflow_ref`s and host groups. Entries of one package that differ in
    nothing but their `job_workflow_ref`s (one per audience, or per pin) are one publisher that lists both; of two that differ in
    their host groups the first's stand."""
    var held = OrderedMap[List[TrustedPublisher]]()
    var entries = list.entries()
    for i in range(len(entries)):
        var packages = _named(entries[i], legacy)
        for p in range(len(packages)):
            var publishers = held.get(packages[p]).or_else(List[TrustedPublisher]())
            var all = _publishers_of_entry(entries[i])
            for m in range(len(all)):
                var at = -1
                for k in range(len(publishers)):
                    if _same_run(publishers[k], all[m]) and publishers[k].repository_id == all[m].repository_id:
                        at = k
                        break
                if at >= 0:
                    # The file refuses two entries of one repository that share a pin, so the pins of a merged entry are new ones.
                    for w in range(len(all[m].called_workflows)):
                        publishers[at].called_workflows.append(all[m].called_workflows[w].copy())
                else:
                    publishers.append(all[m].copy())
            _ = held.insert(packages[p], publishers^)
    return held^


def publishers_of[
    B: Backend
](c: Coordinator[B], state: OpsState, package: String) -> List[TrustedPublisher]:
    """The entries `package` has: the state's own when it holds any (`Some`, empty or not), else those the allow-list file stands
    for."""
    var marks = state.services.get(package)
    if marks and marks.value().trusted_publishers:
        return marks.value().trusted_publishers.value().copy()
    return c.listed_publishers.get(package).or_else(List[TrustedPublisher]())


def judge_run(
    state: OpsState, listed: OrderedMap[List[TrustedPublisher]], who: Verified
) raises Refusal:
    """Whether some package has an entry that admits `who`; if none does, raises the rule broken by the entry that got furthest (a
    token no entry names is refused for its repository)."""
    var furthest = Refusal.REPOSITORY
    var held = List[TrustedPublisher]()
    for i in range(len(state.services)):
        var marks = state.services.value_at(i)
        if marks.trusted_publishers:
            held.extend(marks.trusted_publishers.value().copy())
    for i in range(len(listed)):
        var own = state.services.get(listed.key_at(i))
        if own and own.value().trusted_publishers:
            continue
        held.extend(listed.value_at(i).copy())
    for i in range(len(held)):
        var rule = broken(held[i], who)
        if not rule:
            return
        if rank(rule.value()) > rank(furthest):
            furthest = rule.value()
    raise Refusal(furthest)


struct PublisherJudge(RunJudge):
    """What `Verifier.verify_open` asks about the run of a token: the judgement of `judge_run` over the ops state and the entries
    the allow-list file stands for, as they were when the call began."""

    var state: OpsState
    var listed: OrderedMap[List[TrustedPublisher]]

    def __init__(out self, var state: OpsState, var listed: OrderedMap[List[TrustedPublisher]]):
        self.state = state^
        self.listed = listed^

    def admits(mut self, who: Verified) raises Refusal:
        judge_run(self.state, self.listed, who)


def publisher_admits[
    B: Backend
](c: Coordinator[B], verified: Verified, package: String) -> Optional[Optional[List[String]]]:
    """Whether a token of `verified` may set `package`: some entry of the package admits it. The answer is that entry's host
    groups (none inside: it limits none); none outside: no entry admits the token."""
    var held = publishers_of(c, c.core.ops.state(), package)
    for i in range(len(held)):
        if admits(held[i], verified):
            return Optional[Optional[List[String]]](held[i].host_groups.copy())
    return Optional[Optional[List[String]]]()
