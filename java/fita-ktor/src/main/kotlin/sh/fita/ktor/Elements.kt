package sh.fita.ktor

import kotlinx.coroutines.ThreadContextElement
import sh.fita.FitaIntegration
import kotlin.coroutines.CoroutineContext

/**
 * The call's user on each thread where its coroutine runs: it goes in when the coroutine resumes and comes
 * out when it suspends, like `MDCContext`. Child coroutines inherit the same user.
 */
internal class PersonElement(private val person: Any?) : ThreadContextElement<Any?> {
    companion object Key : CoroutineContext.Key<PersonElement>

    override val key: CoroutineContext.Key<PersonElement> get() = Key

    override fun updateThreadContext(context: CoroutineContext): Any? = FitaIntegration.enter(person)

    override fun restoreThreadContext(context: CoroutineContext, oldState: Any?) {
        FitaIntegration.leave(oldState)
    }
}
